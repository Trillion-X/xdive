//! A chat that comes new goes into the group it belongs to by itself.
//!
//! A small model says which one, by what the groups say they are for (`says`) and what the chat is called. It is the model of
//! the company the chat talks to anyway (`ask` of its row in `agent-harnesses.json`): what a chat is about goes to nobody else.
//! The groups' names (full ancestor paths `Trunk / Branch / Leaf`) and what they say they are for go along with the question.
//! It asks nobody before the person said so (`SORTED_BY`): with `true` each company about its own chats, or the one program
//! they name about all. The chat itself hears nothing of it.
//!
//! What the person arranged stays. Only an AI without a place (or queued in the “Not sorted yet” folder as an unmatched domain
//! gap) goes anywhere, and never into a closed group. A helper goes where the AI that started it is, also into a closed one: it
//! belongs to that AI. Matched questions are recorded once (`ANSWERED`); unmatched or ambiguous answers are never buried in
//! `ANSWERED` — they route into the “Not sorted yet” folder (tracked strictly by a kept id, never by name) and emit a
//! privacy-safe BLAKE3 (`1f:<hex>`) `ORG_GAP_UNMATCHED_DOMAIN` record (`GAPS`) so adding a new branch retroactively matches
//! queued chats.

use super::{kept_up, opened, room_list, same_ai, same_of, tell, there, There, ALL, FILE, GAP_DETECTED};
use crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME;
use crate::state::ServiceState;
use crate::wake;
use keep_lists_of_rows::{Ask, Lists};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::cell::OnceCell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const EVERY: Duration = Duration::from_secs(2);
const PATIENCE: Duration = Duration::from_secs(60);
/// When no answer came: after the first time, and after each later one.
const AGAIN: [Duration; 2] = [Duration::from_secs(60), Duration::from_secs(600)];
const IN_ONE_QUESTION: usize = 20;
/// How long a chat waits after each question that brought no answer about it. After the last one it isn't asked about again
/// until the person chooses anew who sorts.
const ASK_AGAIN_MS: [i64; 4] = [60_000, 600_000, 3_600_000, 6 * 3_600_000];
const TRIES_FOR_A_CHAT: usize = ASK_AGAIN_MS.len() + 1;
/// One program gets this many questions in a round. What is left waits `REST`.
const QUESTIONS_IN_A_ROUND: usize = 3;
const REST: Duration = Duration::from_secs(600);
/// Longer than any answer about `IN_ONE_QUESTION` chats.
const ANSWER_BYTES: usize = 64 * 1024;
const TITLE_CHARS: usize = 200;
/// How long the chat that started a helper has to be away until it counts as gone when its starter has no group yet.
const GONE: Duration = Duration::from_secs(90);
/// The questions that were answered (matched), as hashes, the newest last. No title is in it.
const ANSWERED: &str = "lists-answered.json";
const ANSWERED_KEPT: usize = 2000;
const UNANSWERED: &str = "lists-unanswered.json";
const UNANSWERED_KEPT: usize = 2000;
/// Durable, deduplicated queue of unmatched/ambiguous domain gaps using canonical `1f:<hex>` BLAKE3 content identities. Zero plaintext chat titles.
pub(crate) const GAPS: &str = "lists-gaps.json";
const GAPS_KEPT: usize = 2000;
/// Map from list id to the kept group id of its “Not sorted yet” folder. Never resolved by folder name.
pub(crate) const UNSORTED_FOLDERS: &str = "lists-unsorted-folders.json";
/// Chat keys the person took back from auto-sorting, per list. Zero plaintext chat titles.
pub(crate) const LEFT_ALONE: &str = "lists-left-alone.json";
/// Who and whose key auto-sort writes into the existing list step mechanism.
pub(crate) const WHOSE: &str = "xdive";
const BY: &str = "xDive";
/// Flap-damping cooldown for repeated unmatched domain alerts on the same tree (24 hours).
const GAP_COOLDOWN_MS: i64 = 24 * 60 * 60 * 1000;
/// System holding folder for chats whose domain doesn't match an existing folder yet.
pub(crate) const UNSORTED_FOLDER_NAME: &str = "Not sorted yet";
const UNSORTED_FOLDER_SAYS: &str = "New chats that didn't fit any folder yet. Sorted again when you add a matching folder.";
const UNSORTED_FOLDER_COLOUR: &str = "#F59E0B";
const UNSORTED_FOLDER_ICON: &str = "tray";
/// The setting of this computer that lets new chats be sorted: `true`, or the one program that is asked about every new chat, by
/// its id or an alias. Without it, or with `false`, nobody is asked. Only the person sets it (`capabilities_set_preferences`).
pub(crate) const SORTED_BY: &str = "new_ais_are_sorted_by";

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug, PartialEq)]
struct Group {
    id: String,
    name: String,
    /// Ancestor group names from root trunk down to immediate parent (e.g. `["Ripper", "Drop-in intake"]`).
    ancestors: Vec<String>,
    says: String,
    made_ms: Option<i64>,
    closed: bool,
}

impl Group {
    fn called(&self) -> String {
        if self.ancestors.is_empty() {
            self.name.clone()
        } else {
            format!("{} / {}", self.ancestors.join(" / "), self.name)
        }
    }
}

#[derive(Debug, PartialEq)]
enum MatchOutcome<'a> {
    /// It said nothing about this chat, or named a folder that isn't there. That is no answer.
    Unclear,
    Unique(&'a Group),
    Ambiguous(Vec<String>),
    None,
}

/// Privacy-safe record of an unmatched or ambiguous chat domain using canonical `1f:<hex>` BLAKE3 content identities. Zero plaintext titles or raw keys.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct GapRecord {
    pub(crate) schema_version: String,
    pub(crate) event: String,
    pub(crate) gap_id: String,
    pub(crate) list: String,
    pub(crate) dedupe_key: String,
    pub(crate) cluster_dedupe_key: String,
    pub(crate) key_hash: String,
    pub(crate) title_hash: String,
    pub(crate) group_tree_hash: String,
    pub(crate) workstream_ref: String,
    pub(crate) outcome_code: String,
    #[serde(default)]
    pub(crate) ambiguous_candidates: Vec<String>,
    #[serde(default)]
    pub(crate) unsorted_group_id: Option<String>,
    pub(crate) observed_at_ms: i64,
    pub(crate) cooldown_until_ms: i64,
    pub(crate) status: String,
    #[serde(default)]
    pub(crate) resolved_group_id: Option<String>,
    /// All `(list, key_hash, title_hash, group_tree_hash)` dedupe keys already tried for this gap,
    /// so closing/reopening an unchanged tree doesn't re-ask infinitely while adding a new branch does redrive.
    #[serde(default)]
    pub(crate) seen_dedupe_keys: Vec<String>,
}

/// An AI that has no place yet (or is queued in “Not sorted yet” awaiting a matching folder).
#[derive(Clone, Debug)]
struct New {
    list: String,
    key: String,
    key_hash: String,
    title: String,
    title_hash: String,
    program: String,
    provider: String,
    /// Who runs the model, when its program can be used with several (`only_for`).
    model_provider: String,
    /// The groups it can go into.
    groups: Vec<Group>,
    group_tree_hash: String,
    /// Its spot in the kept “Not sorted yet” folder, when it sits there and is redriven after a tree change.
    from_unsorted: Option<String>,
}

/// An AI that goes into a group.
#[derive(Clone, Debug, PartialEq)]
struct Goes {
    list: String,
    key: String,
    group: String,
    /// Its spot in the kept “Not sorted yet” folder when it was asked about, for one that moves out of there.
    from_unsorted: Option<String>,
    /// Canonical key of the starter chat when this is a quiet helper follow.
    starter: Option<String>,
}

struct PendingPlan {
    plan: RoundPlan,
    tries: usize,
    retry_at: Instant,
}

/// The chats a program was asked about without an answer: how often, and when to ask again. No titles, and kept over a restart.
#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Unanswered {
    /// Whom the person let sort then. Another choice, or off and on again, begins anew.
    by: String,
    chats: BTreeMap<String, (usize, i64)>,
}

#[derive(Default)]
struct Memory {
    answered: Vec<String>,
    unanswered: Unanswered,
    /// Programs that had their questions of a round, and until when they rest.
    resting: HashMap<String, Instant>,
    gaps: Vec<GapRecord>,
    /// How often nobody could be asked, and when to look again.
    failed: HashMap<String, (usize, Instant)>,
    /// Answers already received whose save failed; retried with `AGAIN` backoff without re-asking the AI.
    pending: BTreeMap<String, PendingPlan>,
    /// Since when the chat that started a helper is away.
    away: HashMap<(String, String), Instant>,
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

/// Canonical content identity per `tools/content-identity`: BLAKE3-256 of exact bytes as `1f:<64 lowercase hex>`.
fn content_identity(bytes: &[u8]) -> String {
    format!("1f:{}", blake3::hash(bytes).to_hex())
}

/// Writes JSON to a temporary file in the same folder, syncs it, and renames it into place.
fn write_json_atomic<T: Serialize + ?Sized>(path: &Path, value: &T) -> io::Result<()> {
    let encoded = serde_json::to_string_pretty(value)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?;
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    let file_name = path.file_name().and_then(|name| name.to_str()).unwrap_or("data.json");
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".{file_name}.{}.{seq}.tmp", std::process::id()));
    let written = (|| -> io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        file.write_all(encoded.as_bytes())?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    written
}

fn keep_unreadable_aside(path: &Path, what: &str, reason: &str) {
    let file_name = path.file_name().and_then(|name| name.to_str()).unwrap_or("data.json");
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let stamp = now_ms();
    let mut kept = parent.join(format!("{file_name}.unreadable-{stamp}"));
    let mut n: u32 = 1;
    while kept.exists() {
        kept = parent.join(format!("{file_name}.unreadable-{stamp}-{n}"));
        n += 1;
    }
    match std::fs::rename(path, &kept) {
        Ok(()) => eprintln!(
            "xdive-service: {what} ({file_name}) couldn't be read ({reason}); kept aside as {}.",
            kept.file_name().and_then(|name| name.to_str()).unwrap_or("unreadable")
        ),
        Err(rename_err) => eprintln!(
            "xdive-service: {what} ({file_name}) couldn't be read ({reason}) and couldn't be moved aside ({rename_err})."
        ),
    }
}

/// Reads a JSON file. A missing file is empty. An existing file that can't be read is kept beside under another name, logged, and skipped.
fn read_json_or_keep<T: DeserializeOwned + Default>(path: &Path, what: &str) -> T {
    let raw = match std::fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return T::default(),
        Err(err) => {
            keep_unreadable_aside(path, what, &err.to_string());
            return T::default();
        }
    };
    match serde_json::from_str(&raw) {
        Ok(parsed) => parsed,
        Err(err) => {
            keep_unreadable_aside(path, what, &err.to_string());
            T::default()
        }
    }
}

pub(crate) fn read_gaps(state: &ServiceState) -> Vec<GapRecord> {
    read_json_or_keep(&state.data_dir_resolved().join(GAPS), "unmatched chat gaps")
}

fn read_unsorted_folders(state: &ServiceState) -> BTreeMap<String, String> {
    read_json_or_keep(
        &state.data_dir_resolved().join(UNSORTED_FOLDERS),
        "kept unsorted folder ids",
    )
}

fn save_unsorted_folder_id(state: &ServiceState, list: &str, id: &str) {
    let mut folders = read_unsorted_folders(state);
    folders.insert(list.to_string(), id.to_string());
    if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(UNSORTED_FOLDERS), &folders) {
        eprintln!("xdive-service: kept unsorted folder ids couldn't be saved: {err}");
    }
}

fn read_left_alone(state: &ServiceState) -> BTreeMap<String, BTreeSet<String>> {
    read_json_or_keep(
        &state.data_dir_resolved().join(LEFT_ALONE),
        "chats left where the person put them",
    )
}

fn save_left_alone(state: &ServiceState, left_alone: &BTreeMap<String, BTreeSet<String>>) {
    if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(LEFT_ALONE), left_alone) {
        eprintln!("xdive-service: chats left alone couldn't be saved: {err}");
    }
}

fn save_gaps_file(state: &ServiceState, gaps: &[GapRecord]) {
    let start = gaps.len().saturating_sub(GAPS_KEPT);
    if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(GAPS), &gaps[start..]) {
        eprintln!("xdive-service: unmatched chat gaps couldn't be saved: {err}");
    }
}

fn broadcast_gap_state(state: &ServiceState, list: &str, gaps: &[GapRecord], unsorted_group_id: Option<&str>) {
    let open_count = gaps.iter().filter(|g| g.status == "open" && g.list == list).count();
    state.broadcast_ws(&json!({
        "type": GAP_DETECTED,
        "event": "ORG_GAP_UPDATED",
        "list": list,
        "open_count": open_count,
        "unsorted_group_id": unsorted_group_id,
        "sorting_on": is_sorting_on(state),
    }));
}

pub(crate) fn on_sort_undone(
    state: &ServiceState,
    touched_keys: &[(String, String)],
    unsorted_after: &[(String, Option<String>)],
) {
    if touched_keys.is_empty() {
        return;
    }
    let mut left_alone = read_left_alone(state);
    let mut changed_left = false;
    for (list, key) in touched_keys {
        if left_alone.entry(list.clone()).or_default().insert(key.clone()) {
            changed_left = true;
        }
    }
    if changed_left {
        save_left_alone(state, &left_alone);
    }
    let mut gaps = read_gaps(state);
    let mut changed_gaps = false;
    for (list, key) in touched_keys {
        let key_hash = content_identity(key.as_bytes());
        for gap in gaps.iter_mut().filter(|g| g.status == "open" && g.list == *list && g.key_hash == key_hash) {
            gap.status = "undone".to_string();
            changed_gaps = true;
        }
    }
    if changed_gaps {
        save_gaps_file(state, &gaps);
    }
    for (list, uid) in unsorted_after {
        broadcast_gap_state(state, list, &gaps, uid.as_deref());
    }
}

pub(crate) fn on_sort_redone(
    state: &ServiceState,
    touched_keys: &[(String, String)],
    changed_rows: &[Value],
    unsorted_after: &[(String, Option<String>)],
) {
    if touched_keys.is_empty() {
        return;
    }
    let mut left_alone = read_left_alone(state);
    let mut changed_left = false;
    for (list, key) in touched_keys {
        if let Some(keys) = left_alone.get_mut(list) {
            if keys.remove(key) {
                changed_left = true;
            }
            if keys.is_empty() {
                left_alone.remove(list);
            }
        }
    }
    if changed_left {
        save_left_alone(state, &left_alone);
    }
    let unsorted_map: HashMap<&str, Option<&str>> = unsorted_after
        .iter()
        .map(|(list, uid)| (list.as_str(), uid.as_deref()))
        .collect();
    let mut gaps = read_gaps(state);
    let mut changed_gaps = false;
    for (list, key) in touched_keys {
        let Some(uid) = unsorted_map.get(list.as_str()).copied().flatten() else { continue };
        let in_unsorted = changed_rows.iter().any(|row| {
            row["list"] == list.as_str()
                && row["key"] == key.as_str()
                && row["also"] != true
                && row["parent"].as_str() == Some(uid)
        });
        if !in_unsorted {
            continue;
        }
        let key_hash = content_identity(key.as_bytes());
        for gap in gaps.iter_mut().filter(|g| g.status == "undone" && g.list == *list && g.key_hash == key_hash) {
            gap.status = "open".to_string();
            changed_gaps = true;
        }
    }
    if changed_gaps {
        save_gaps_file(state, &gaps);
    }
    for (list, uid) in unsorted_after {
        broadcast_gap_state(state, list, &gaps, uid.as_deref());
    }
}

pub(crate) fn is_sorting_on(state: &ServiceState) -> bool {
    matches!(who_sorts(state), Some(Sorts::EachItsOwn | Sorts::Only(_)))
}

pub(crate) fn tell_sorting(state: &ServiceState) {
    state.broadcast_ws(&json!({
        "type": GAP_DETECTED,
        "event": "ORG_SORTING_CHANGED",
        "sorting_on": is_sorting_on(state),
    }));
}

/// Finds the “Not sorted yet” folder strictly by its kept row id, never by name.
pub(crate) fn find_unsorted_folder(rows: &[Value], kept_id: Option<&str>) -> Option<(String, bool)> {
    let kept_id = kept_id?;
    rows.iter()
        .find(|row| row["key"].is_null() && row["id"].as_str() == Some(kept_id))
        .and_then(|row| Some((row["id"].as_str()?.to_string(), row["closed"] == true)))
}

pub(crate) fn find_unsorted_folder_for_list(state: &ServiceState, list: &str, rows: &[Value]) -> Option<(String, bool)> {
    let folders = read_unsorted_folders(state);
    find_unsorted_folder(rows, folders.get(list).map(String::as_str))
}

impl Memory {
    fn read(state: &ServiceState) -> Memory {
        let dir = state.data_dir_resolved();
        Memory {
            answered: read_json_or_keep(&dir.join(ANSWERED), "answered new-chat questions"),
            gaps: read_json_or_keep(&dir.join(GAPS), "unmatched chat gaps"),
            unanswered: read_json_or_keep(&dir.join(UNANSWERED), "chats nothing was answered about"),
            ..Memory::default()
        }
    }

    fn is_due(&self, question: &String, list: &str, key_hash: &str, dedupe_key: &str) -> bool {
        if self.answered.contains(question) {
            return false;
        }
        if self.has_pending_ask(list, question) {
            return false;
        }
        if self.failed.get(question).is_some_and(|(_, again)| *again > Instant::now()) {
            return false;
        }
        if self.unanswered.chats.get(&in_unanswered(list, key_hash)).is_some_and(|(tries, again)| *tries >= TRIES_FOR_A_CHAT || *again > now_ms()) {
            return false;
        }
        // An open gap for this chat is skipped while neither its title nor the candidate folder tree changed.
        if self.gaps.iter().any(|gap| {
            gap.status == "open"
                && gap.list == list
                && gap.key_hash == key_hash
                && (gap.dedupe_key == dedupe_key || gap.seen_dedupe_keys.iter().any(|k| k == dedupe_key))
        }) {
            return false;
        }
        true
    }

    fn has_pending_ask(&self, list: &str, ask_hash: &str) -> bool {
        self.pending.get(list).is_some_and(|pending| {
            pending.plan.matched.iter().any(|m| m.ask_hash == ask_hash)
                || pending.plan.unmatched.iter().any(|u| u.ask_hash == ask_hash)
        })
    }

    fn keep_pending(&mut self, list: String, plan: RoundPlan, tries_before: usize) {
        let tries = tries_before + 1;
        let retry_at = Instant::now() + AGAIN[tries_before.min(AGAIN.len() - 1)];
        if let Some(existing) = self.pending.get_mut(&list) {
            for item in plan.matched {
                if !existing.plan.matched.iter().any(|m| m.ask_hash == item.ask_hash) {
                    existing.plan.matched.push(item);
                }
            }
            for item in plan.unmatched {
                if !existing.plan.unmatched.iter().any(|u| u.ask_hash == item.ask_hash) {
                    existing.plan.unmatched.push(item);
                }
            }
            existing.tries = existing.tries.max(tries);
            existing.retry_at = existing.retry_at.max(retry_at);
        } else {
            self.pending.insert(list, PendingPlan { plan, tries, retry_at });
        }
    }

    fn open_gap(&self, list: &str, key_hash: &str) -> Option<&GapRecord> {
        self.gaps.iter().find(|gap| gap.status == "open" && gap.list == list && gap.key_hash == key_hash)
    }

    fn open_count(&self, list: &str) -> usize {
        self.gaps.iter().filter(|gap| gap.status == "open" && gap.list == list).count()
    }

    fn save_gaps(&mut self, state: &ServiceState) {
        let old = self.gaps.len().saturating_sub(GAPS_KEPT);
        if old > 0 {
            self.gaps.drain(..old);
        }
        if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(GAPS), &self.gaps) {
            eprintln!("xdive-service: unmatched chat gaps couldn't be saved: {err}");
        }
    }

    fn record_gap(
        &mut self,
        state: &ServiceState,
        new: &New,
        dedupe_key: String,
        outcome_code: &str,
        ambiguous_candidates: Vec<String>,
        unsorted_group_id: Option<String>,
    ) -> (GapRecord, bool) {
        let now = now_ms();
        let cluster_dedupe_key = content_identity(
            format!("{}|{}|{}", new.list, outcome_code, new.group_tree_hash).as_bytes(),
        );
        let throttled = self.gaps.iter().any(|gap| {
            gap.status == "open"
                && gap.cluster_dedupe_key == cluster_dedupe_key
                && gap.cooldown_until_ms > now
        });
        let dedupe_hex = dedupe_key.strip_prefix("1f:").unwrap_or(&dedupe_key);
        let gap_id = format!("gap_{}", &dedupe_hex[..dedupe_hex.len().min(16)]);
        let workstream_ref = format!("thread:{}", new.key_hash);
        if let Some(existing) = self
            .gaps
            .iter_mut()
            .find(|gap| gap.list == new.list && gap.key_hash == new.key_hash && gap.status == "open")
        {
            existing.gap_id = gap_id;
            existing.dedupe_key = dedupe_key.clone();
            existing.cluster_dedupe_key = cluster_dedupe_key;
            existing.title_hash = new.title_hash.clone();
            existing.group_tree_hash = new.group_tree_hash.clone();
            existing.outcome_code = outcome_code.to_string();
            existing.ambiguous_candidates = ambiguous_candidates;
            if unsorted_group_id.is_some() {
                existing.unsorted_group_id = unsorted_group_id;
            }
            existing.observed_at_ms = now;
            if !throttled {
                existing.cooldown_until_ms = now + GAP_COOLDOWN_MS;
            }
            if !existing.seen_dedupe_keys.contains(&dedupe_key) {
                existing.seen_dedupe_keys.push(dedupe_key);
            }
            let record = existing.clone();
            self.save_gaps(state);
            return (record, throttled);
        }
        let record = GapRecord {
            schema_version: "1.0".to_string(),
            event: "ORG_GAP_UNMATCHED_DOMAIN".to_string(),
            gap_id,
            list: new.list.clone(),
            dedupe_key: dedupe_key.clone(),
            cluster_dedupe_key,
            key_hash: new.key_hash.clone(),
            title_hash: new.title_hash.clone(),
            group_tree_hash: new.group_tree_hash.clone(),
            workstream_ref,
            outcome_code: outcome_code.to_string(),
            ambiguous_candidates,
            unsorted_group_id,
            observed_at_ms: now,
            cooldown_until_ms: now + GAP_COOLDOWN_MS,
            status: "open".to_string(),
            resolved_group_id: None,
            seen_dedupe_keys: vec![dedupe_key],
        };
        self.gaps.push(record.clone());
        self.save_gaps(state);
        (record, throttled)
    }

    fn resolve_gap(&mut self, state: &ServiceState, list: &str, key_hash: &str, status: &str, resolved_group_id: Option<String>) -> bool {
        let mut changed = false;
        for gap in self.gaps.iter_mut().filter(|g| g.status == "open" && g.list == list && g.key_hash == key_hash) {
            gap.status = status.to_string();
            gap.resolved_group_id = resolved_group_id.clone();
            changed = true;
        }
        if changed {
            self.save_gaps(state);
        }
        changed
    }

    fn was_answered(&mut self, state: &ServiceState, questions: Vec<String>) {
        if questions.is_empty() {
            return;
        }
        self.failed.retain(|question, _| !questions.contains(question));
        self.answered.extend(questions);
        let old = self.answered.len().saturating_sub(ANSWERED_KEPT);
        self.answered.drain(..old);
        if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(ANSWERED), &self.answered) {
            eprintln!("xdive-service: what was answered about new chats couldn't be saved: {err}");
        }
    }

    /// Another choice of who sorts gives every chat its tries again, and what the one before answered no longer counts.
    fn sorted_by(&mut self, state: &ServiceState, who: &Sorts) {
        let by = who.in_words();
        if self.unanswered.by == by {
            return;
        }
        let had_some = !self.unanswered.chats.is_empty();
        self.unanswered = Unanswered { by, chats: BTreeMap::new() };
        self.resting.clear();
        self.pending.clear();
        if had_some {
            self.save_unanswered(state);
        }
    }

    fn got_no_answer<'a>(&mut self, state: &ServiceState, about: impl IntoIterator<Item = &'a New>) {
        let mut any = false;
        for new in about {
            let (tries, again) = self.unanswered.chats.entry(in_unanswered(&new.list, &new.key_hash)).or_default();
            *again = now_ms() + ASK_AGAIN_MS[(*tries).min(ASK_AGAIN_MS.len() - 1)];
            *tries += 1;
            any = true;
        }
        if !any {
            return;
        }
        while self.unanswered.chats.len() > UNANSWERED_KEPT {
            let Some(oldest) = self.unanswered.chats.iter().min_by_key(|(_, (_, again))| *again).map(|(chat, _)| chat.clone()) else { break };
            self.unanswered.chats.remove(&oldest);
        }
        self.save_unanswered(state);
    }

    fn got_an_answer<'a>(&mut self, state: &ServiceState, about: impl IntoIterator<Item = &'a New>) {
        let before = self.unanswered.chats.len();
        for new in about {
            self.unanswered.chats.remove(&in_unanswered(&new.list, &new.key_hash));
        }
        if self.unanswered.chats.len() < before {
            self.save_unanswered(state);
        }
    }

    fn save_unanswered(&self, state: &ServiceState) {
        if let Err(err) = write_json_atomic(&state.data_dir_resolved().join(UNANSWERED), &self.unanswered) {
            eprintln!("xdive-service: which chats got no answer couldn't be saved: {err}");
        }
    }

    fn has_failed(&mut self, question: String) {
        let times = self.failed.get(&question).map_or(0, |(times, _)| *times);
        self.failed.insert(question, (times + 1, Instant::now() + AGAIN[times.min(AGAIN.len() - 1)]));
    }
}

fn in_unanswered(list: &str, key_hash: &str) -> String {
    format!("{list}|{key_hash}")
}

/// Decouples headless background sorting from `ws_subscriber_count() == 0` when the person has opted in.
/// When sorting is off (`Sorts::Nobody`), does zero work headless.
fn should_run_loop(state: &ServiceState) -> bool {
    if !state.data_dir_resolved().join(FILE).exists() || !has_groups(state) {
        return false;
    }
    match who_sorts(state) {
        Some(Sorts::EachItsOwn | Sorts::Only(_)) => true,
        _ => state.ws_subscriber_count() > 0,
    }
}

pub(crate) fn start(state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) -> io::Result<JoinHandle<()>> {
    thread::Builder::new().name("xdive-ais-arrive".into()).spawn(move || {
        let mut memory = Memory::read(&state);
        while !shutdown.load(Ordering::Acquire) {
            thread::sleep(EVERY);
            if !should_run_loop(&state) {
                continue;
            }
            let here = there(&state.list_actors(None)["actors"]);
            round(&state, &here, &came(&state, &here), &ask, &mut memory);
        }
    })
}

/// When each of these came. The store is asked once, and only when somebody wants to know.
fn came<'a>(state: &'a ServiceState, here: &'a [There]) -> impl Fn(&str) -> Option<i64> + 'a {
    let all = OnceCell::new();
    move |key| {
        let all = all.get_or_init(|| state.identities().who_are(here.iter().map(|there| there.key.trim_start_matches("ai:"))));
        all.get(key).map(|who| who.created_at_ms)
    }
}

fn is_of_ais(list: &str) -> bool {
    list == ALL || list.starts_with("ais-")
}

fn has_groups(state: &ServiceState) -> bool {
    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    opened(state, &mut held).is_ok_and(|open| {
        let of_ais = open.lists.lists().into_iter().filter_map(|list| list["id"].as_str().filter(|id| is_of_ais(id)).map(String::from));
        of_ais.into_iter().any(|id| open.lists.show(&id, &[], &|_| None).iter().any(|row| row["key"].is_null()))
    })
}

fn in_list<'a>(here: &'a [There], list: &'a str) -> impl Iterator<Item = &'a There> {
    here.iter().filter(move |there| list == ALL || there.row["room_id"].as_str().is_some_and(|room| room_list(room) == list))
}

fn keys(here: &[There], list: &str) -> Vec<String> {
    in_list(here, list).map(|there| there.key.clone()).collect()
}

/// A group's id holds the microsecond it was made in.
fn made_ms(id: &str) -> Option<i64> {
    i64::from_str_radix(id.strip_prefix('g')?.split('-').next()?, 16).ok().map(|micros| micros / 1000)
}

fn groups(rows: &[Value]) -> Vec<Group> {
    let text = |row: &Value, field: &str| row[field].as_str().unwrap_or("").to_string();
    let by_id: HashMap<&str, (&str, Option<&str>)> = rows
        .iter()
        .filter(|row| row["key"].is_null() && row["name"].is_string())
        .filter_map(|row| {
            let id = row["id"].as_str()?;
            let name = row["name"].as_str()?;
            Some((id, (name, row["parent"].as_str())))
        })
        .collect();
    let ancestor_chain = |start_id: &str, first_parent: Option<&str>| {
        let mut chain = Vec::new();
        let mut seen = HashSet::new();
        seen.insert(start_id);
        let mut cursor = first_parent;
        while let Some(pid) = cursor {
            if !seen.insert(pid) {
                break;
            }
            let Some(&(pname, next_parent)) = by_id.get(pid) else { break };
            if !pname.is_empty() {
                chain.push(pname.to_string());
            }
            cursor = next_parent;
        }
        chain.reverse();
        chain
    };
    let mut all: Vec<Group> = rows
        .iter()
        .filter(|row| row["key"].is_null() && row["name"].is_string())
        .map(|row| {
            let id = text(row, "id");
            let ancestors = ancestor_chain(&id, row["parent"].as_str());
            Group {
                made_ms: made_ms(&id),
                name: text(row, "name"),
                ancestors,
                says: text(row, "says"),
                closed: row["closed"] == true,
                id,
            }
        })
        .collect();
    // The same order however the person arranges them: a new order is no new question.
    all.sort_by(|a, b| a.id.cmp(&b.id));
    all
}

/// Who has no place in the lists yet: helpers that follow their starter, top-level chats to ask about,
/// and open gaps whose chats were manually placed by the person.
fn without_a_place(
    lists: &Lists,
    here: &[There],
    came: &dyn Fn(&str) -> Option<i64>,
    same: &dyn Fn(&str) -> Option<String>,
    memory: &Memory,
    unsorted_ids: &BTreeMap<String, String>,
    left_alone: &BTreeMap<String, BTreeSet<String>>,
) -> (Vec<Goes>, Vec<Goes>, Vec<New>, Vec<(String, String)>) {
    let (mut immediate_helpers, mut delayed_helpers, mut new, mut user_resolved_gaps) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for list in lists.lists().iter().filter_map(|list| list["id"].as_str()).filter(|id| is_of_ais(id)) {
        let present = keys(here, list);
        let rows = lists.show(list, &present, same);
        let all_groups = groups(&rows);
        if all_groups.is_empty() {
            continue;
        }
        let unsorted_id = find_unsorted_folder(&rows, unsorted_ids.get(list).map(String::as_str)).map(|(id, _)| id);
        let row_of = |key: &str| rows.iter().find(|row| row["key"] == key && row["also"] != true);
        for There { key, row } in in_list(here, list) {
            let resolved_key = same(key).unwrap_or_else(|| key.clone());
            if left_alone.get(list).is_some_and(|keys| keys.contains(key) || keys.contains(&resolved_key)) {
                continue;
            }
            let is_also_somewhere = rows.iter().any(|row| row["key"] == key.as_str() && row["also"] == true);
            let existing_row = row_of(key);
            let is_pinned = existing_row.is_some_and(|r| r["pinned"] == true);
            let has_order = existing_row.is_none_or(|r| r["order"].is_string());
            let key_hash = content_identity(key.as_bytes());
            let open_gap = memory.open_gap(list, &key_hash);
            let in_unsorted = open_gap.is_some()
                && !is_pinned
                && !is_also_somewhere
                && unsorted_id.as_deref().is_some_and(|uid| existing_row.is_some_and(|r| r["parent"].as_str() == Some(uid)));

            let has_a_place = is_also_somewhere || has_order || is_pinned;
            if open_gap.is_some() && has_a_place && !in_unsorted {
                // Person manually moved, pinned, or cross-linked this chat out of “Not sorted yet”.
                user_resolved_gaps.push((list.to_string(), key_hash));
                continue;
            }
            // One that only helps for a moment is gone again before anybody looks for it.
            if (has_a_place && !in_unsorted) || row["ephemeral"] == true {
                continue;
            }
            if let Some(starter) = row["parent"].as_str().map(|starter| format!("ai:{starter}")) {
                // If the starter already has a persisted group in lists.sqlite, persist the helper's
                // group membership immediately (`INHERITED_PARENT`); visual nesting under the starter
                // stays intact in Swift while live (`row.parent == above.parent`).
                let starter_group = row_of(&starter)
                    .and_then(|r| r["parent"].as_str())
                    .filter(|id| all_groups.iter().any(|g| g.id == *id));
                if let Some(group) = starter_group {
                    let starter_here = present.contains(&starter);
                    let target = Goes { list: list.to_string(), key: key.clone(), group: group.to_string(), from_unsorted: None, starter: Some(starter) };
                    if starter_here {
                        immediate_helpers.push(target);
                    } else {
                        delayed_helpers.push(target);
                    }
                }
                continue;
            }
            let title: String = row["session_title"].as_str().unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ").chars().take(TITLE_CHARS).collect();
            let Some(came) = came(key.trim_start_matches("ai:")).filter(|_| !title.is_empty()) else { continue };
            let is_queued_gap = open_gap.is_some();
            // Candidate folders exclude closed folders and the kept “Not sorted yet” folder (by id, never by name).
            // Queued unmatched gaps relax the `made_ms < came` cutoff so newly created branches/leaves match retroactively.
            let candidate_groups: Vec<Group> = all_groups
                .iter()
                .filter(|group| {
                    !group.closed
                        && unsorted_id.as_deref() != Some(group.id.as_str())
                        && (is_queued_gap || group.made_ms.is_none_or(|made| made < came))
                })
                .cloned()
                .collect();
            if !candidate_groups.is_empty() {
                let text = |field: &str| row[field].as_str().unwrap_or("").to_string();
                let group_tree_hash = content_identity(in_words(&candidate_groups).as_bytes());
                let title_hash = content_identity(title.as_bytes());
                new.push(New {
                    list: list.to_string(),
                    key: key.clone(),
                    key_hash,
                    title,
                    title_hash,
                    program: text("program"),
                    provider: text("provider"),
                    model_provider: text("model_provider"),
                    groups: candidate_groups,
                    group_tree_hash,
                    from_unsorted: in_unsorted.then(|| spot(existing_row)),
                });
            }
        }
    }
    (immediate_helpers, delayed_helpers, new, user_resolved_gaps)
}

/// Where a row stands among the others.
fn spot(row: Option<&Value>) -> String {
    row.and_then(|row| row["order"].as_str()).unwrap_or("").to_string()
}

fn in_words(groups: &[Group]) -> String {
    groups.iter().map(|group| {
        let says = if group.says.is_empty() { String::new() } else { format!(": {}", group.says) };
        format!("- {}{says}\n", group.called())
    }).collect()
}

fn question(groups: &str, titles: &[&str]) -> String {
    let titles: String = titles.iter().enumerate().map(|(n, title)| format!("{}. “{title}”\n", n + 1)).collect();
    format!(
        "A person keeps their AI chats in folders. Each folder says what belongs in it:\n{groups}\n\
         For each chat: in which folder would the person look for it? Decide each one on its own, by what it is about. \
         Use the full folder path when nested (for example \"Trunk / Branch / Leaf\"). When none fits, \"none\".\n\n{titles}\n\
         Answer only with JSON: {{\"1\": \"Folder\", ...}}"
    )
}

/// The answers by number. Nothing when it isn't one.
fn answers(said: &str) -> Option<Value> {
    if said.len() > ANSWER_BYTES {
        return None;
    }
    serde_json::from_str::<Value>(said.get(said.find('{')?..=said.rfind('}')?)?).ok().filter(Value::is_object)
}

/// Resolves the model's folder answer against candidate groups, distinguishing unique matches from ambiguity and no-match.
fn meant<'a>(said: &str, groups: &'a [Group]) -> MatchOutcome<'a> {
    let said = said.trim().to_lowercase();
    if said.trim_matches(['.', '"']) == "none" {
        return MatchOutcome::None;
    }
    let line = |group: &Group| format!("{}: {}", group.called(), group.says).to_lowercase();
    let leaf_line = |group: &Group| format!("{}: {}", group.name, group.says).to_lowercase();
    let legacy = |group: &Group| {
        group.ancestors.last().map(|parent| format!("{} (inside {parent})", group.name).to_lowercase())
    };
    let resolve = |matches: Vec<&'a Group>| match matches.len() {
        0 => None,
        1 => Some(MatchOutcome::Unique(matches[0])),
        _ => Some(MatchOutcome::Ambiguous(matches.into_iter().map(Group::called).collect())),
    };
    // 1. Exact full ancestor path (`Trunk / Branch / Leaf`), full line (`Path: says`), or legacy `Leaf (inside Parent)`.
    let exact: Vec<&Group> = groups
        .iter()
        .filter(|group| {
            group.called().to_lowercase() == said
                || (!group.says.is_empty() && line(group) == said)
                || legacy(group).is_some_and(|l| l == said)
        })
        .collect();
    if let Some(outcome) = resolve(exact) {
        return outcome;
    }
    // 2. Fallback to bare leaf name (unique only; colliding leaf names across branches report Ambiguous).
    let by_leaf: Vec<&Group> = groups
        .iter()
        .filter(|group| {
            group.name.to_lowercase() == said || (!group.says.is_empty() && leaf_line(group) == said)
        })
        .collect();
    resolve(by_leaf).unwrap_or(MatchOutcome::Unclear)
}

/// Who may be asked about new chats.
#[derive(PartialEq)]
enum Sorts {
    Nobody,
    EachItsOwn,
    Only(String),
}

impl Sorts {
    fn in_words(&self) -> String {
        match self {
            Sorts::Nobody => "nobody".to_string(),
            Sorts::EachItsOwn => "each its own".to_string(),
            Sorts::Only(named) => format!("only {named}"),
        }
    }
}

/// Whom the person lets sort new chats. None when the settings can't be read just now, while another program writes them:
/// they may name somebody, so nobody else is asked meanwhile.
fn who_sorts(state: &ServiceState) -> Option<Sorts> {
    let settings = match std::fs::read_to_string(state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME)) {
        Ok(settings) => serde_json::from_str::<Value>(&settings).ok()?,
        Err(problem) if problem.kind() == io::ErrorKind::NotFound => Value::Null,
        Err(_) => return None,
    };
    match &settings[SORTED_BY] {
        Value::Null | Value::Bool(false) => Some(Sorts::Nobody),
        Value::Bool(true) => Some(Sorts::EachItsOwn),
        named => named.as_str().map(|named| if named.trim().is_empty() { Sorts::Nobody } else { Sorts::Only(named.trim().to_string()) }),
    }
}

/// The row whose model is asked about a chat: the one the person named, and then never another. Without one, its own
/// program's, or another one of the same company. Nobody's, when that program can talk to several companies and it isn't
/// known that this chat talks to the one that would be asked.
fn who_answers<'a>(programs: &'a [Value], named: &str, New { program, provider, model_provider, .. }: &New) -> Option<&'a Value> {
    if !named.is_empty() {
        let row = programs.iter().find(|row| row["id"] == named)
            .or_else(|| programs.iter().find(|row| row["aliases"].as_array().is_some_and(|all| all.iter().any(|alias| alias == named))));
        return row.filter(|row| row["ask"]["cmd"].is_array());
    }
    let can = |row: &&Value| {
        row["ask"]["cmd"].is_array() && row["ask"]["only_for"].as_array().is_none_or(|only| only.iter().any(|one| one == model_provider.as_str()))
    };
    programs.iter().filter(can).find(|row| row["id"] == program.as_str())
        .or_else(|| programs.iter().filter(can).find(|row| !provider.is_empty() && row["provider"] == provider.as_str()))
}

/// The exact arguments, empty ones too: `--tools ""` is how a program is started without any tool. A title can say anything,
/// so only programs that have no tool for this question have an `ask` in the catalog.
fn asked_with(program: &Value) -> Vec<String> {
    program["ask"]["cmd"].as_array().into_iter().flatten().filter_map(Value::as_str).map(String::from).collect()
}

fn ask(program: &Value, question: &str) -> Result<String, String> {
    let (rules, _) = wake::load_runtime_rules_and_catalog(None);
    let path = wake::search_path(None, &rules);
    let mut argv = asked_with(program);
    let name = argv.first().cloned().ok_or_else(|| "It can't be asked.".to_string())?;
    argv[0] = wake::which_program(&name, &path, None).ok_or_else(|| format!("{name} isn't on this computer."))?;
    // In a folder of nobody's project, so that no project's instructions come along.
    let done = wake::run_subprocess_once(&argv, Some(question), PATIENCE, Some(&path), Some(&std::env::temp_dir()));
    match done.why_not(&[0], &rules) {
        Some(why) => Err(why),
        None => done.answer(&program["ask"]).ok_or_else(|| "It answered nothing.".to_string()),
    }
}

fn broadcast_gap_event(state: &ServiceState, record: &GapRecord, open_count: usize, throttled: bool) {
    state.broadcast_ws(&json!({
        "type": GAP_DETECTED,
        "event": record.event,
        "schema_version": record.schema_version,
        "gap_id": record.gap_id,
        "list": record.list,
        "dedupe_key": record.dedupe_key,
        "workstream_ref": record.workstream_ref,
        "outcome_code": record.outcome_code,
        "ambiguous_candidates": record.ambiguous_candidates,
        "unsorted_group_id": record.unsorted_group_id,
        "open_count": open_count,
        "throttled": throttled,
        "observed_at_ms": record.observed_at_ms,
        "cooldown_until_ms": record.cooldown_until_ms,
    }));
}

fn log_outcome(outcome_code: &str, list: &str, key_hash: &str, detail: &str) {
    eprintln!(
        "xdive-service: {}",
        json!({
            "event": "lists_arrive_outcome",
            "outcome_code": outcome_code,
            "list": list,
            "key_hash": key_hash,
            "detail": detail,
        })
    );
}

const NOTHING_SORTED: &str = "__nothing_sorted__";

struct PlannedMatch {
    goes: Goes,
    ask_hash: String,
    key_hash: String,
    group_called: String,
}

struct RoundUnmatched {
    new: New,
    ask_hash: String,
    dedupe_key: String,
    outcome_code: &'static str,
    ambiguous_candidates: Vec<String>,
}

#[derive(Default)]
struct RoundPlan {
    matched: Vec<PlannedMatch>,
    unmatched: Vec<RoundUnmatched>,
}

fn sorted_words(count: usize) -> String {
    format!("sorted {count} chat{}", if count == 1 { "" } else { "s" })
}

/// Looks once who came, asks where they belong, and lets them in.
fn round(state: &ServiceState, here: &[There], came: &dyn Fn(&str) -> Option<i64>, ask: &dyn Fn(&Value, &str) -> Result<String, String>, memory: &mut Memory) {
    let unsorted_ids = read_unsorted_folders(state);
    let left_alone = read_left_alone(state);
    memory.gaps = read_gaps(state);
    let (immediate_helpers, delayed_helpers, new, user_resolved_gaps) = {
        let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(open) = opened(state, &mut held) else { return };
        without_a_place(&open.lists, here, came, &same_of(state, here.iter().map(|there| there.key.as_str())), memory, &unsorted_ids, &left_alone)
    };
    for (list, key_hash) in user_resolved_gaps {
        if memory.resolve_gap(state, &list, &key_hash, "resolved_by_user", None) {
            state.broadcast_ws(&json!({
                "type": GAP_DETECTED,
                "event": "ORG_GAP_RESOLVED",
                "list": list,
                "workstream_ref": format!("thread:{key_hash}"),
                "open_count": memory.open_count(&list),
            }));
        }
    }
    // Helpers whose starter already has a persisted group inherit it immediately (`INHERITED_PARENT`).
    if !immediate_helpers.is_empty() {
        let_in_quiet(state, here, &immediate_helpers);
    }
    // Helpers whose starter already left wait `GONE` before settling so a momentary disconnect doesn't detach them.
    memory.away.retain(|(list, key), _| delayed_helpers.iter().any(|goes| goes.list == *list && goes.key == *key));
    let ready_delayed: Vec<Goes> = delayed_helpers
        .into_iter()
        .filter(|goes| {
            memory.away.entry((goes.list.clone(), goes.key.clone())).or_insert_with(Instant::now).elapsed() >= GONE
        })
        .collect();
    if !ready_delayed.is_empty() {
        let_in_quiet(state, here, &ready_delayed);
    }

    let who = who_sorts(state);
    if let Some(who) = &who {
        memory.sorted_by(state, who);
    }
    let asks = |new: &New| content_identity(format!("{}\n{}\n{}\n{}", new.list, new.key, new.title, in_words(&new.groups)).as_bytes());
    let dedupe_of = |new: &New| content_identity(format!("{}|{}|{}|{}", new.list, new.key_hash, new.title_hash, new.group_tree_hash).as_bytes());
    let due: Vec<New> = new
        .into_iter()
        .filter(|new| memory.is_due(&asks(new), &new.list, &new.key_hash, &dedupe_of(new)))
        .collect();
    if due.is_empty() && memory.pending.is_empty() {
        return;
    }
    let named = match &who {
        Some(Sorts::Nobody) => return,
        Some(Sorts::EachItsOwn) => String::new(),
        Some(Sorts::Only(named)) => named.clone(),
        None => return due.iter().for_each(|new| memory.has_failed(asks(new))),
    };
    // Retry saving any answers we already have whose waiting time elapsed — never re-ask the AI for them.
    let now = Instant::now();
    let ready_lists: Vec<String> = memory
        .pending
        .iter()
        .filter(|(_, pending)| pending.retry_at <= now)
        .map(|(list, _)| list.clone())
        .collect();
    for list in ready_lists {
        if let Some(pending) = memory.pending.remove(&list) {
            if let Err(plan) = apply_round_plan(state, here, &list, pending.plan, memory) {
                memory.keep_pending(list, plan, pending.tries);
            }
        }
    }
    if due.is_empty() {
        return;
    }
    let (_, programs) = wake::load_runtime_rules_and_catalog(None);
    let mut questions: BTreeMap<(String, String, String), (&Value, Vec<New>)> = BTreeMap::new();
    for new in due {
        let Some(program) = who_answers(&programs, &named, &new) else {
            if !named.is_empty() {
                eprintln!("xdive-service: “{named}” is set to sort new chats, but it can't be asked. Nobody else is.");
            }
            log_outcome("DEFERRED_NO_CLASSIFIER", &new.list, &new.key_hash, &new.program);
            // Its program may still write down who it talks to.
            memory.has_failed(asks(&new));
            continue;
        };
        let id = program["id"].as_str().unwrap_or("");
        if memory.resting.get(id).is_some_and(|until| *until > Instant::now()) {
            continue;
        }
        let which = (new.list.clone(), id.to_string(), in_words(&new.groups));
        questions.entry(which).or_insert_with(|| (program, Vec::new())).1.push(new);
    }
    let mut plans: BTreeMap<String, RoundPlan> = BTreeMap::new();
    let mut asked: HashMap<String, usize> = HashMap::new();
    let mut silent: BTreeSet<String> = BTreeSet::new();
    'questions: for ((list, id, groups_text), (program, all)) in questions {
        for some in all.chunks(IN_ONE_QUESTION) {
            // One that just didn't answer isn't asked about the others either. It would have been their turn: it counts for them.
            if silent.contains(&id) {
                memory.got_no_answer(state, some);
                continue;
            }
            let times = asked.entry(id.clone()).or_default();
            if *times == QUESTIONS_IN_A_ROUND {
                memory.resting.insert(id.clone(), Instant::now() + REST);
                break;
            }
            // Titles go out only while the person still wants that.
            if who_sorts(state) != who {
                break 'questions;
            }
            *times += 1;
            let titles: Vec<&str> = some.iter().map(|new| new.title.as_str()).collect();
            // The lists are free meanwhile: whoever got a place by then keeps it.
            let said = ask(program, &question(&groups_text, &titles))
                .and_then(|said| answers(&said).ok_or_else(|| "It didn't answer the question.".to_string()));
            if let Err(why) = &said {
                eprintln!("xdive-service: {} didn't say where {} new belong: {why}", program["name"].as_str().unwrap_or("The model"), some.len());
                silent.insert(id.clone());
                memory.got_no_answer(state, some);
                continue;
            }
            let Ok(said) = said else { continue };
            let meant: Vec<(&New, MatchOutcome)> = some
                .iter()
                .enumerate()
                .map(|(n, new)| (new, said[(n + 1).to_string()].as_str().map_or(MatchOutcome::Unclear, |said| meant(said, &new.groups))))
                .collect();
            let is_unclear = |outcome: &MatchOutcome| matches!(outcome, MatchOutcome::Unclear);
            memory.got_no_answer(state, meant.iter().filter(|(_, outcome)| is_unclear(outcome)).map(|(new, _)| *new));
            memory.got_an_answer(state, meant.iter().filter(|(_, outcome)| !is_unclear(outcome)).map(|(new, _)| *new));
            let plan = plans.entry(list.clone()).or_default();
            for (new, outcome) in meant {
                match outcome {
                    // It stays where it is, and isn't filed as one that fits nowhere.
                    MatchOutcome::Unclear => {}
                    MatchOutcome::Unique(group) => {
                        plan.matched.push(PlannedMatch {
                            goes: Goes {
                                list: list.clone(),
                                key: new.key.clone(),
                                group: group.id.clone(),
                                from_unsorted: new.from_unsorted.clone(),
                                starter: None,
                            },
                            ask_hash: asks(new),
                            key_hash: new.key_hash.clone(),
                            group_called: group.called(),
                        });
                    }
                    MatchOutcome::Ambiguous(candidates) => {
                        plan.unmatched.push(RoundUnmatched {
                            new: new.clone(),
                            ask_hash: asks(new),
                            dedupe_key: dedupe_of(new),
                            outcome_code: "GAP_AMBIGUOUS",
                            ambiguous_candidates: candidates,
                        });
                    }
                    MatchOutcome::None => {
                        plan.unmatched.push(RoundUnmatched {
                            new: new.clone(),
                            ask_hash: asks(new),
                            dedupe_key: dedupe_of(new),
                            outcome_code: "GAP_NO_MATCH",
                            ambiguous_candidates: Vec::new(),
                        });
                    }
                }
            }
        }
    }
    let now = who_sorts(state);
    if now.is_some() && now != who {
        // Switched off, or somebody else sorts now: nothing moves any more.
        return;
    }
    for (list, plan) in plans {
        // While the settings can't be read, nobody knows whether it's still wanted. The answer is kept.
        if now.is_none() {
            memory.keep_pending(list, plan, 0);
            continue;
        }
        if let Err(plan) = apply_round_plan(state, here, &list, plan, memory) {
            memory.keep_pending(list, plan, 0);
        }
    }
}

fn apply_round_plan(state: &ServiceState, here: &[There], list: &str, plan: RoundPlan, memory: &mut Memory) -> Result<(), RoundPlan> {
    let left_alone = read_left_alone(state);
    let unsorted_ids = read_unsorted_folders(state);
    let present = keys(here, list);
    let same = same_ai(state);
    let mut effective_unsorted: Option<String> = None;
    let mut placed_matches: Vec<usize> = Vec::new();
    let mut answered_hashes: Vec<String> = Vec::new();
    let mut resolved_matched: Vec<(String, String)> = Vec::new();
    let mut recorded_unmatched: Vec<usize> = Vec::new();

    let result = {
        let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
        kept_up(state, &mut held, list).and_then(|lists| {
            let ask = Ask { list, by: BY, whose: WHOSE, present: &present, same: &same, label: "AIs", room: None };
            lists.together(&ask, |step| {
                let mut sorted_count: usize = 0;
                let rows = step.show();
                let is_left_alone = |key: &str| {
                    let resolved_key = same(key).unwrap_or_else(|| key.to_string());
                    left_alone.get(list).is_some_and(|keys| keys.contains(key) || keys.contains(&resolved_key))
                };
                let row_matches_key = |r: &Value, key: &str| {
                    let resolved_key = same(key).unwrap_or_else(|| key.to_string());
                    r["key"].as_str().is_some_and(|k| k == key || k == resolved_key)
                };
                let is_group_closed = |group_id: &str| {
                    rows.iter().any(|row| row["id"] == group_id && row["closed"] == true)
                };
                let is_group_present = |group_id: &str| {
                    rows.iter().any(|row| row["id"] == group_id && row["key"].is_null())
                };
                let kept_unsorted = find_unsorted_folder(&rows, unsorted_ids.get(list).map(String::as_str));
                let kept_unsorted_id = kept_unsorted.as_ref().map(|(uid, _)| uid.clone());
                let mut open_unsorted_id = kept_unsorted.and_then(|(uid, closed)| (!closed).then_some(uid));
                let still_in_unsorted_folder = |key: &str| {
                    let Some(uid) = kept_unsorted_id.as_deref() else { return false };
                    let is_also = rows.iter().any(|r| row_matches_key(r, key) && r["also"] == true);
                    let in_folder = rows
                        .iter()
                        .find(|r| row_matches_key(r, key) && r["also"] != true)
                        .is_some_and(|r| r["parent"].as_str() == Some(uid) && r["pinned"] != true);
                    in_folder && !is_also
                };
                let stands_at = |key: &str| spot(rows.iter().find(|r| row_matches_key(r, key) && r["also"] != true));

                for (idx, item) in plan.matched.iter().enumerate() {
                    let goes = &item.goes;
                    if is_left_alone(&goes.key) {
                        answered_hashes.push(item.ask_hash.clone());
                        continue;
                    }
                    if is_group_closed(&goes.group) {
                        log_outcome("SKIPPED_PRE_EXISTING", list, &item.key_hash, "closed_while_thinking");
                        answered_hashes.push(item.ask_hash.clone());
                        continue;
                    }
                    if let Some(stood) = &goes.from_unsorted {
                        // One the person put to another spot meanwhile, in that folder too, stays where they put it.
                        if !still_in_unsorted_folder(&goes.key) || stands_at(&goes.key) != *stood || !is_group_present(&goes.group) {
                            answered_hashes.push(item.ask_hash.clone());
                            continue;
                        }
                        match step.run("move", &json!({ "rows": [goes.key], "into": goes.group })) {
                            Ok(_) => {
                                sorted_count += 1;
                                placed_matches.push(idx);
                                resolved_matched.push((goes.key.clone(), goes.group.clone()));
                                answered_hashes.push(item.ask_hash.clone());
                            }
                            Err(_) => {
                                log_outcome("SKIPPED_GONE", list, &item.key_hash, "move_failed");
                                answered_hashes.push(item.ask_hash.clone());
                            }
                        }
                    } else {
                        match step.arrive(&goes.key, &goes.group) {
                            Ok(true) => {
                                sorted_count += 1;
                                placed_matches.push(idx);
                                resolved_matched.push((goes.key.clone(), goes.group.clone()));
                                answered_hashes.push(item.ask_hash.clone());
                            }
                            Ok(false) => {
                                answered_hashes.push(item.ask_hash.clone());
                            }
                            Err(_) => {
                                log_outcome("SKIPPED_GONE", list, &item.key_hash, "arrive_failed");
                                answered_hashes.push(item.ask_hash.clone());
                            }
                        }
                    }
                }

                for (idx, item) in plan.unmatched.iter().enumerate() {
                    if is_left_alone(&item.new.key) {
                        continue;
                    }
                    if item.new.from_unsorted.is_some() {
                        // Only keep/update an open gap while the chat is still in “Not sorted yet”.
                        if still_in_unsorted_folder(&item.new.key) {
                            recorded_unmatched.push(idx);
                        }
                        continue;
                    }
                    let is_also = rows.iter().any(|r| row_matches_key(r, &item.new.key) && r["also"] == true);
                    let Some(existing) = rows.iter().find(|r| row_matches_key(r, &item.new.key) && r["also"] != true) else {
                        continue;
                    };
                    let placed = existing["order"].is_string() || existing["pinned"] == true;
                    if is_also || placed {
                        continue;
                    }
                    if open_unsorted_id.is_none() && kept_unsorted_id.is_none() {
                        let args = json!({
                            "name": UNSORTED_FOLDER_NAME,
                            "says": UNSORTED_FOLDER_SAYS,
                            "colour": UNSORTED_FOLDER_COLOUR,
                            "icon": UNSORTED_FOLDER_ICON,
                        });
                        let made = step.run("add", &args)?.1;
                        if let Some(uid) = made.first().cloned() {
                            step.keep_if_nonempty(&uid);
                            // Before the step is kept: a stop in between must not lead to a second folder.
                            save_unsorted_folder_id(state, list, &uid);
                            open_unsorted_id = Some(uid);
                        }
                    }
                    if let Some(uid) = open_unsorted_id.as_deref() {
                        match step.arrive(&item.new.key, uid) {
                            Ok(true) => {
                                sorted_count += 1;
                                recorded_unmatched.push(idx);
                            }
                            Ok(false) => {}
                            Err(_) => {
                                log_outcome("SKIPPED_GONE", list, &item.new.key_hash, "unsorted_arrive_failed");
                            }
                        }
                    }
                }
                effective_unsorted = open_unsorted_id.clone().or_else(|| kept_unsorted_id.clone());

                if sorted_count == 0 {
                    return Err(NOTHING_SORTED.to_string());
                }
                Ok((sorted_words(sorted_count), sorted_count))
            }).map(|(changed, _)| {
                tell(state, &changed);
            }).map_err(crate::state::ServiceError::Internal)
        })
    };

    let nothing_placed = matches!(&result, Err(problem) if problem.message() == NOTHING_SORTED);
    if let Err(problem) = result {
        if !nothing_placed {
            eprintln!("xdive-service: new chats couldn't be sorted in {list}: {}", problem.message());
            return Err(plan);
        }
        // `together` reverted the empty edit, so no holding folder was created.
    }

    for idx in placed_matches {
        let item = &plan.matched[idx];
        log_outcome("ASSIGNED", list, &item.key_hash, &item.group_called);
    }

    // Only matched items are persisted to ANSWERED; gaps live in GAPS for retroactive redrive.
    memory.was_answered(state, answered_hashes);

    let mut any_resolved = false;
    for (key, group_id) in resolved_matched {
        let key_hash = content_identity(key.as_bytes());
        if memory.resolve_gap(state, list, &key_hash, "resolved", Some(group_id)) {
            any_resolved = true;
        }
    }
    for idx in recorded_unmatched {
        let item = &plan.unmatched[idx];
        let (record, throttled) = memory.record_gap(
            state,
            &item.new,
            item.dedupe_key.clone(),
            item.outcome_code,
            item.ambiguous_candidates.clone(),
            effective_unsorted.clone(),
        );
        log_outcome(item.outcome_code, list, &item.new.key_hash, &record.gap_id);
        broadcast_gap_event(state, &record, memory.open_count(list), throttled);
    }
    if any_resolved {
        state.broadcast_ws(&json!({
            "type": GAP_DETECTED,
            "event": "ORG_GAP_RESOLVED",
            "list": list,
            "open_count": memory.open_count(list),
        }));
    }
    Ok(())
}

fn let_in_quiet(state: &ServiceState, here: &[There], goes: &[Goes]) {
    if goes.is_empty() {
        return;
    }
    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    let same = same_ai(state);
    for Goes { list, key, group, starter, .. } in goes {
        let present = keys(here, list);
        let ask = Ask { list, by: "", whose: "", present: &present, same: &same, label: "AIs", room: None };
        let result = kept_up(state, &mut held, list).and_then(|lists| {
            let changed = match starter.as_deref() {
                Some(starter) => lists.arrive_following(key, group, starter, WHOSE, &ask),
                None => lists.arrive(key, group, &ask),
            };
            changed.map_err(crate::state::ServiceError::Internal)
        });
        match result {
            Ok(changed) => {
                if !changed.is_empty() {
                    let key_hash = content_identity(key.as_bytes());
                    log_outcome("INHERITED_PARENT", list, &key_hash, group);
                    tell(state, &changed);
                }
            }
            Err(problem) => eprintln!("xdive-service: {key} didn't get into its group: {}", problem.message()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{folder, start};
    use super::*;
    use crate::identities::ResolveIdentityReq;
    use serde_json::json;
    use std::cell::RefCell;

    const NOW: i64 = i64::MAX;

    fn chat(key: &str, title: &str) -> Value {
        json!({ "id": key, "canonical_key": key, "room_id": "main", "session_title": title, "program": "claude-code", "provider": "claude" })
    }

    fn call(state: &ServiceState, op: &str, args: Value) -> Value {
        crate::socket::dispatch_op(state, op, args.as_object().unwrap(), None, None).unwrap_or_else(|e| panic!("{op}: {}", e.message()))
    }

    /// Two groups, one inside the other, and what is in them.
    struct World {
        state: ServiceState,
        folder: std::path::PathBuf,
        here: Vec<There>,
        memory: Memory,
        asked: RefCell<Vec<(String, String)>>,
    }

    impl World {
        fn new(name: &str) -> World {
            let folder = folder(name);
            let state = start(&folder);
            let films = call(&state, "lists_add", json!({ "name": "Films", "says": "Everything that moves" }))["made"][0].clone();
            call(&state, "lists_add", json!({ "rows": [{ "name": "Live" }], "into": films }));
            let world = World { state, folder, here: Vec::new(), memory: Memory::default(), asked: RefCell::default() };
            world.sorted_by(json!(true));
            world
        }

        fn sorted_by(&self, who: Value) {
            call(&self.state, "capabilities_set_preferences", json!({ (SORTED_BY): who }));
        }

        fn come(&mut self, rows: &[Value]) {
            self.here = there(&json!(rows));
        }

        fn round(&mut self, came: i64, answer: Result<&str, &str>) {
            let ask = |program: &Value, question: &str| {
                self.asked.borrow_mut().push((program["id"].as_str().unwrap().to_string(), question.to_string()));
                answer.map(String::from).map_err(String::from)
            };
            round(&self.state, &self.here, &|_| Some(came), &ask, &mut self.memory);
        }

        fn asked(&self) -> usize {
            self.asked.borrow().len()
        }

        fn close(&self, group: &str, closed: bool) -> Value {
            let rows = call(&self.state, "lists_show", json!({}))["rows"].take();
            let id = &rows.as_array().unwrap().iter().find(|row| row["name"] == group).unwrap()["id"];
            call(&self.state, "lists_close", json!({ "row": id, "closed": closed }))
        }

        /// Each chat with the group it is in.
        fn places(&self) -> Vec<String> {
            let present = keys(&self.here, "ais-main");
            let rows = call(&self.state, "lists_show", json!({ "present": present }))["rows"].take();
            let rows = rows.as_array().unwrap();
            let name = |id: &Value| rows.iter().find(|row| row["id"] == *id).and_then(|row| row["name"].as_str()).unwrap_or("-").to_string();
            rows.iter().filter_map(|row| Some(format!("{} {}", row["key"].as_str()?.trim_start_matches("ai:"), name(&row["parent"])))).collect()
        }
    }

    impl Drop for World {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.folder);
        }
    }

    /// It looks every two seconds, also when nobody comes.
    #[test]
    fn a_round_with_fifty_asks_the_identities_as_often_as_one_with_ten() {
        let mut world = World::new("arrive-fifty");
        world.sorted_by(json!(false));
        let mut asked = |count: usize| {
            let chats: Vec<Value> = (0..count).map(|n| chat(&format!("t3:thread-{n}"), "Taxes")).collect();
            for n in 0..count {
                let req = ResolveIdentityReq { canonical_key: format!("t3:thread-{n}"), ..Default::default() };
                world.state.identities().resolve_or_assign(req).unwrap();
            }
            world.come(&chats);
            let before = world.state.identities().times_asked();
            round(&world.state, &world.here, &came(&world.state, &world.here), &|_, _| Err(String::new()), &mut world.memory);
            world.state.identities().times_asked() - before
        };
        let (ten, fifty) = (asked(10), asked(50));
        assert!(ten == fifty && ten > 0, "{ten} times for ten, {fifty} for fifty");
    }

    #[test]
    fn a_new_chat_goes_where_it_belongs_and_is_asked_about_once() {
        let mut world = World::new("arrive-new");
        world.come(&[chat("a", "Cut the\ntrailer"), chat("b", "Taxes"), chat("c", "Tonight's stream")]);
        let (_, heard) = world.state.subscribe_ws();
        world.round(NOW, Ok("Sure:\n```json\n{\"1\": \"films\", \"2\": \"none\", \"3\": \"Films / Live\"}\n```"));
        assert_eq!(world.places(), ["a Films", "c Live", "b Not sorted yet"]);
        let (program, question) = world.asked.borrow()[0].clone();
        assert_eq!(program, "claude-code");
        assert!(question.contains("- Films: Everything that moves\n- Films / Live\n"), "{question}");
        assert!(question.contains("1. “Cut the trailer”\n2. “Taxes”\n3. “Tonight's stream”\n"), "{question}");
        let msgs: Vec<String> = heard.try_iter().collect();
        assert!(msgs.iter().any(|m| m.contains(super::super::CHANGED)));
        assert!(msgs.iter().any(|m| m.contains(GAP_DETECTED) && m.contains("ORG_GAP_UNMATCHED_DOMAIN")));
        // The one that fits nowhere is asked about again only when its title or the groups change.
        world.round(NOW, Ok("{}"));
        assert_eq!(world.asked(), 1);
        world.come(&[chat("a", "Cut the trailer"), chat("b", "A film about taxes"), chat("c", "Tonight's stream")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!(world.asked(), 2);
        let places = world.places();
        assert!(places.contains(&"b Films".to_string()), "{places:?}");
        assert!(places.contains(&"a Films".to_string()), "{places:?}");
        assert!(places.contains(&"c Live".to_string()), "{places:?}");
        // Gap resolved once b moved out of “Not sorted yet”.
        assert_eq!(world.memory.open_count("ais-main"), 0);
    }

    #[test]
    fn depth_three_paths_disambiguate_identical_leaf_names_and_flag_ambiguity() {
        let mut world = World::new("arrive-depth3");
        let ripper = call(&world.state, "lists_add", json!({ "name": "Ripper", "says": "External intake" }))["made"][0].clone();
        let intake = call(&world.state, "lists_add", json!({ "rows": [{ "name": "Drop-in intake" }], "into": ripper }))["made"][0].clone();
        call(&world.state, "lists_add", json!({ "rows": [{ "name": "Social saves", "says": "X bookmarks" }], "into": intake }));
        let archive = call(&world.state, "lists_add", json!({ "name": "Archive", "says": "Old things" }))["made"][0].clone();
        let old_in = call(&world.state, "lists_add", json!({ "rows": [{ "name": "Old intake" }], "into": archive }))["made"][0].clone();
        call(&world.state, "lists_add", json!({ "rows": [{ "name": "Social saves", "says": "Retired saves" }], "into": old_in }));

        world.come(&[chat("x1", "Bookmark thread from X"), chat("x2", "Ambiguous save")]);
        world.round(
            NOW,
            Ok("{\"1\": \"Ripper / Drop-in intake / Social saves\", \"2\": \"Social saves\"}"),
        );
        let question = world.asked.borrow()[0].1.clone();
        assert!(question.contains("- Ripper / Drop-in intake / Social saves: X bookmarks\n"), "{question}");
        assert!(question.contains("- Archive / Old intake / Social saves: Retired saves\n"), "{question}");

        let places = world.places();
        assert!(places.contains(&"x1 Social saves".to_string()), "{places:?}");
        assert!(places.contains(&"x2 Not sorted yet".to_string()), "{places:?}");

        // Verify x1 landed specifically inside Ripper's Social saves (not Archive's).
        let shown = call(&world.state, "lists_show", json!({ "present": ["ai:x1", "ai:x2"] }))["rows"].take();
        let rows = shown.as_array().unwrap();
        let x1_parent = rows.iter().find(|r| r["key"] == "ai:x1").unwrap()["parent"].as_str().unwrap();
        let x1_grandparent = rows.iter().find(|r| r["id"] == x1_parent).unwrap()["parent"].as_str().unwrap();
        assert_eq!(x1_grandparent, intake.as_str().unwrap());

        // Verify x2 recorded GAP_AMBIGUOUS in lists-gaps.json with zero plaintext title.
        let gaps_disk = std::fs::read_to_string(world.state.data_dir_resolved().join(GAPS)).unwrap();
        assert!(!gaps_disk.contains("Ambiguous save"), "plaintext title leaked: {gaps_disk}");
        assert!(!gaps_disk.contains("ai:x2"), "raw key leaked: {gaps_disk}");
        let gaps: Vec<GapRecord> = serde_json::from_str(&gaps_disk).unwrap();
        assert_eq!(gaps.len(), 1);
        assert_eq!(gaps[0].outcome_code, "GAP_AMBIGUOUS");
        assert_eq!(gaps[0].ambiguous_candidates.len(), 2);
        assert!(gaps[0].workstream_ref.starts_with("thread:1f:"));
        assert_eq!(gaps[0].workstream_ref.len(), "thread:1f:".len() + 64);
        assert!(gaps[0].key_hash.starts_with("1f:") && gaps[0].key_hash.len() == 67);
        assert!(gaps[0].title_hash.starts_with("1f:") && gaps[0].title_hash.len() == 67);
        assert!(gaps[0].group_tree_hash.starts_with("1f:") && gaps[0].group_tree_hash.len() == 67);
        assert!(gaps[0].dedupe_key.starts_with("1f:") && gaps[0].dedupe_key.len() == 67);
    }

    #[test]
    fn ood_gap_emits_hashed_queue_and_retroactively_matches_after_new_branch_added() {
        let mut world = World::new("arrive-ood-redrive");
        let (_, heard) = world.state.subscribe_ws();
        let shown_init = call(&world.state, "lists_show", json!({}))["rows"].take();
        let max_initial_made = shown_init
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|r| r["id"].as_str().and_then(made_ms))
            .max()
            .unwrap_or(0);
        let chat_came = max_initial_made + 1;

        world.come(&[chat("ood1", "Quantum sourdough fermentation telemetry")]);
        world.round(chat_came, Ok("{\"1\": \"none\"}"));

        // Routed to “Not sorted yet”, NOT buried in ANSWERED.
        assert_eq!(world.places(), ["ood1 Not sorted yet"]);
        assert!(
            !world.state.data_dir_resolved().join(ANSWERED).exists(),
            "none answer must not be buried in lists-answered.json"
        );

        // Durable privacy-safe BLAKE3 (`1f:<hex>`) gap queue on disk — zero plaintext titles!
        let gaps_disk = std::fs::read_to_string(world.state.data_dir_resolved().join(GAPS)).unwrap();
        assert!(!gaps_disk.contains("Quantum"), "plaintext title leaked: {gaps_disk}");
        assert!(!gaps_disk.contains("sourdough"), "plaintext title leaked: {gaps_disk}");
        assert!(!gaps_disk.contains("ood1"), "raw key leaked: {gaps_disk}");
        let gaps: Vec<GapRecord> = serde_json::from_str(&gaps_disk).unwrap();
        assert_eq!(gaps.len(), 1);
        assert_eq!(gaps[0].event, "ORG_GAP_UNMATCHED_DOMAIN");
        assert_eq!(gaps[0].outcome_code, "GAP_NO_MATCH");
        assert_eq!(gaps[0].status, "open");
        assert!(gaps[0].workstream_ref.starts_with("thread:1f:") && gaps[0].workstream_ref.len() == "thread:1f:".len() + 64);
        assert!(gaps[0].dedupe_key.starts_with("1f:") && gaps[0].dedupe_key.len() == 67);

        // WS broadcast + read-only lists_gaps RPC report open_count == 1 with zero plaintext titles.
        let ws_msgs: Vec<String> = heard.try_iter().collect();
        let gap_msg = ws_msgs.iter().find(|m| m.contains(GAP_DETECTED)).expect("lists:gap_detected WS event");
        assert!(!gap_msg.contains("Quantum"), "plaintext leaked in WS event: {gap_msg}");
        let rpc = call(&world.state, "lists_gaps", json!({}));
        assert_eq!(rpc["ok"], true);
        assert_eq!(rpc["open_count"], 1);
        assert!(rpc["unsorted_group_id"].is_string());
        assert!(!rpc.to_string().contains("Quantum"));

        // Sleep briefly so the newly created branch strictly has made_ms > chat_came.
        std::thread::sleep(Duration::from_millis(5));
        let culinary = call(&world.state, "lists_add", json!({ "name": "Culinary", "says": "Food science" }))["made"][0].clone();
        let ferm = call(&world.state, "lists_add", json!({ "rows": [{ "name": "Fermentation", "says": "Sourdough and cultures" }], "into": culinary }))["made"][0].clone();
        assert!(made_ms(ferm.as_str().unwrap()).unwrap() > chat_came);

        // Next round retroactively re-evaluates queued chat despite made_ms > came!
        world.round(chat_came, Ok("{\"1\": \"Culinary / Fermentation\"}"));
        assert_eq!(world.asked(), 2);
        let q2 = world.asked.borrow()[1].1.clone();
        assert!(q2.contains("- Culinary / Fermentation: Sourdough and cultures\n"), "{q2}");
        assert!(!q2.contains(UNSORTED_FOLDER_NAME), "holding folder itself must not be offered as a classifier option: {q2}");
        assert_eq!(world.places(), ["ood1 Fermentation"]);

        // Gap is now resolved, RPC open_count == 0, and matched question identity (`1f:<hex>`) is in ANSWERED (with zero plaintext).
        let rpc_after = call(&world.state, "lists_gaps", json!({}));
        assert_eq!(rpc_after["open_count"], 0);
        let answered_disk = std::fs::read_to_string(world.state.data_dir_resolved().join(ANSWERED)).unwrap();
        assert!(!answered_disk.contains("Quantum"));
        let answered_ids: Vec<String> = serde_json::from_str(&answered_disk).unwrap();
        assert!(!answered_ids.is_empty());
        assert!(answered_ids.iter().all(|id| id.starts_with("1f:") && id.len() == 67), "{answered_ids:?}");
    }

    #[test]
    fn content_identity_matches_blake3_canonical_vector() {
        assert_eq!(
            content_identity(b""),
            "1f:af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
        );
    }

    #[test]
    fn headless_sorting_runs_when_opted_in_and_skips_when_off() {
        let world = World::new("arrive-headless");
        assert_eq!(world.state.ws_subscriber_count(), 0);
        // Opted in (EachItsOwn) -> runs headless!
        assert!(should_run_loop(&world.state));
        // Opted in (Only program) -> runs headless!
        world.sorted_by(json!("claude-code"));
        assert!(should_run_loop(&world.state));
        // Off -> does zero work headless!
        world.sorted_by(json!(false));
        assert!(!should_run_loop(&world.state));
        // Off with WS subscriber attached -> allowed (for helper settling when UI is open).
        let _ws = world.state.subscribe_ws();
        assert!(should_run_loop(&world.state));
    }

    #[test]
    fn what_the_person_arranged_stays() {
        let mut world = World::new("arrive-stays");
        world.come(&[chat("old", "A film")]);
        // It was here before the groups were.
        world.round(1, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (0, vec!["old -".to_string()]));
        // Put outside every group, or pinned, by hand.
        world.come(&[chat("out", "A film"), chat("pin", "A film")]);
        let present = json!(["ai:out", "ai:pin"]);
        call(&world.state, "lists_add", json!({ "rows": ["ai:out"], "into": "", "present": present }));
        call(&world.state, "lists_pin", json!({ "rows": ["ai:pin"], "present": present }));
        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"Films\"}"));
        assert_eq!(world.asked(), 0);
        // A name that two groups have, and one that none has.
        let groups = |names: [&str; 2]| {
            names.map(|name| Group { id: name.into(), name: name.into(), ancestors: Vec::new(), says: String::new(), made_ms: None, closed: false })
        };
        assert!(matches!(meant("Films", &groups(["Films", "films"])), MatchOutcome::Ambiguous(_)));
        assert_eq!(meant("Books", &groups(["Films", "Live"])), MatchOutcome::Unclear);
        assert_eq!(meant("none", &groups(["Films", "Live"])), MatchOutcome::None);
        assert!(matches!(meant(" live ", &groups(["Films", "Live"])), MatchOutcome::Unique(g) if g.id == "Live"));
        let says = [Group { says: "Food".into(), ..groups(["Kitchen", ""])[0].clone() }];
        assert!(matches!(meant("Kitchen: Food", &says), MatchOutcome::Unique(_)));
    }

    #[test]
    fn the_same_is_not_asked_again_after_a_restart_an_undo_or_a_new_order() {
        let mut world = World::new("arrive-once");
        let taxes = [chat("b", "Taxes")];
        world.come(&taxes);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        world.memory = Memory::read(&world.state);
        world.come(&[]);
        world.round(NOW, Err("never asked"));
        world.come(&taxes);
        // User pins Films (order change only, not a new candidate folder).
        let shown_after_sort = call(&world.state, "lists_show", json!({}));
        let sort_step = shown_after_sort["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();
        let films = shown_after_sort["rows"].as_array().unwrap().iter().find(|row| row["name"] == "Films").unwrap()["id"].clone();
        let live = shown_after_sort["rows"].as_array().unwrap().iter().find(|row| row["name"] == "Live").unwrap()["id"].clone();
        assert!(films.as_str() < live.as_str());
        call(&world.state, "lists_pin", json!({ "rows": [films] }));
        world.round(NOW, Err("never asked"));
        assert_eq!((world.asked(), world.places()), (1, vec!["b Not sorted yet".to_string()]));
        // Undo the sort step specifically (the pin after it stays): b goes back, and is not asked again even after a restart and a new folder.
        call(&world.state, "lists_undo", json!({ "step": sort_step }));
        let after_undo = call(&world.state, "lists_show", json!({}));
        let films_after = after_undo["rows"].as_array().unwrap().iter().find(|row| row["id"] == films).unwrap();
        assert_eq!(films_after["pinned"], true, "pin made after sorting must stay");
        world.memory = Memory::read(&world.state);
        world.round(NOW, Err("never asked"));
        call(&world.state, "lists_add", json!({ "name": "Finance", "says": "Taxes and bills" }));
        world.round(NOW, Err("never asked"));
        assert_eq!((world.asked(), world.places()), (1, vec!["b -".to_string()]));
        let kept = std::fs::read_to_string(world.state.data_dir_resolved().join(GAPS)).unwrap();
        assert!(!kept.contains("Taxes"), "{kept}");
    }

    #[test]
    fn sort_and_undo_restores_everything_and_keeps_the_persons_own_last_step() {
        let mut world = World::new("arrive-undo-own");
        world.come(&[chat("own", "Own chat"), chat("a", "Cut the trailer"), chat("b", "Tonight's stream")]);
        // The person makes their own move before xDive sorts.
        call(&world.state, "lists_pin", json!({ "rows": ["ai:own"], "present": ["ai:own", "ai:a", "ai:b"] }));
        let steps_before = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap().len();

        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"Films / Live\"}"));
        let steps_after_sort = call(&world.state, "lists_show", json!({}))["steps"].take();
        let steps_after_sort = steps_after_sort.as_array().unwrap();
        assert_eq!(steps_after_sort.len(), steps_before + 1, "one round must be one step: {steps_after_sort:?}");
        assert_eq!(steps_after_sort[0]["says"], "xDive sorted 2 chats", "{steps_after_sort:?}");
        assert_eq!(steps_after_sort[0]["by"], "xDive", "{steps_after_sort:?}");
        let sort_step = steps_after_sort[0]["step"].as_i64().unwrap();

        let places = world.places();
        assert!(places.contains(&"a Films".to_string()) && places.contains(&"b Live".to_string()), "{places:?}");

        // One Undo takes all of xDive's sort back, while leaving the person's own last step intact.
        let undone = call(&world.state, "lists_undo", json!({}));
        assert_eq!(undone["says"], "You undid: xDive sorted 2 chats", "{undone}");
        let places_after_undo = world.places();
        assert!(places_after_undo.contains(&"a -".to_string()) && places_after_undo.contains(&"b -".to_string()), "{places_after_undo:?}");

        let shown = call(&world.state, "lists_show", json!({ "present": ["ai:own", "ai:a", "ai:b"] }));
        let own_row = shown["rows"].as_array().unwrap().iter().find(|r| r["key"] == "ai:own").unwrap();
        assert_eq!(own_row["pinned"], true, "person's own pin must still be there");
        let steps_remaining = shown["steps"].as_array().unwrap();
        assert_eq!(steps_remaining.len(), steps_before, "person's own step must still be there to undo: {steps_remaining:?}");

        // Redo puts the round back; a second undo takes it back again.
        let redone = call(&world.state, "lists_redo", json!({ "step": sort_step }));
        assert_eq!(redone["says"], "xDive sorted 2 chats", "{redone}");
        let places_after_redo = world.places();
        assert!(places_after_redo.contains(&"a Films".to_string()) && places_after_redo.contains(&"b Live".to_string()), "{places_after_redo:?}");

        // Single-chat singular wording.
        world.come(&[chat("own", "Own chat"), chat("a", "Cut the trailer"), chat("b", "Tonight's stream"), chat("solo", "Film notes")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        let solo_steps = call(&world.state, "lists_show", json!({}))["steps"].take();
        assert_eq!(solo_steps[0]["says"], "xDive sorted 1 chat", "{solo_steps:?}");
    }

    #[test]
    fn undone_chat_stays_after_restart_another_round_and_folder_changes_until_person_moves_it() {
        let mut world = World::new("arrive-undone-stays");
        world.come(&[chat("a", "Film editing tips")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!(world.asked(), 1);
        assert_eq!(world.places(), ["a Films"]);

        call(&world.state, "lists_undo", json!({}));
        assert_eq!(world.places(), ["a -"]);

        // Remembered by key with zero plaintext title on disk.
        let left_alone_path = world.state.data_dir_resolved().join("lists-left-alone.json");
        let raw = std::fs::read_to_string(&left_alone_path).expect("lists-left-alone.json should exist");
        assert!(raw.contains("ai:a"), "expected chat key in {raw}");
        assert!(!raw.contains("Film editing tips"), "chat title must never be stored: {raw}");

        // Another round, a restart, a new folder, a rename and a description change: still stays unplaced and not re-asked.
        world.round(NOW, Err("never asked"));
        world.memory = Memory::read(&world.state);
        world.round(NOW, Err("never asked"));
        let new_folder = call(&world.state, "lists_add", json!({ "name": "Editing", "says": "Video editing" }))["made"][0].clone();
        world.round(NOW, Err("never asked"));
        call(&world.state, "lists_name", json!({ "row": new_folder, "name": "Post" }));
        world.round(NOW, Err("never asked"));
        call(&world.state, "lists_says", json!({ "row": new_folder, "says": "All film editing" }));
        world.round(NOW, Err("never asked"));
        assert_eq!((world.asked(), world.places()), (1, vec!["a -".to_string()]));

        // If the person later moves such a chat themselves, their move simply counts.
        call(&world.state, "lists_move", json!({ "rows": ["ai:a"], "into": new_folder, "present": ["ai:a"] }));
        assert_eq!(world.places(), ["a Post"]);
    }

    #[test]
    fn switching_on_with_thirty_old_chats_is_one_step_and_one_undo() {
        let mut world = World::new("arrive-thirty");
        let rows: Vec<Value> = (0..30).map(|i| chat(&format!("c{i:02}"), &format!("Film note {i}"))).collect();
        world.come(&rows);
        let answer: serde_json::Map<String, Value> = (1..=20).map(|n| (n.to_string(), json!("Films"))).collect();
        let answer_json = serde_json::to_string(&Value::Object(answer)).unwrap();
        let steps_before = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap().len();

        world.round(NOW, Ok(&answer_json));
        assert_eq!(world.asked(), 2, "30 chats take two questions of at most 20");
        let steps_after = call(&world.state, "lists_show", json!({}))["steps"].take();
        let steps_after = steps_after.as_array().unwrap();
        assert_eq!(steps_after.len(), steps_before + 1, "all 30 chats must be one step: {steps_after:?}");
        assert_eq!(steps_after[0]["says"], "xDive sorted 30 chats", "{steps_after:?}");
        let places = world.places();
        assert_eq!(places.iter().filter(|p| p.ends_with(" Films")).count(), 30, "{places:?}");

        call(&world.state, "lists_undo", json!({}));
        let places_after = world.places();
        assert_eq!(places_after.iter().filter(|p| p.ends_with(" -")).count(), 30, "{places_after:?}");
    }

    #[test]
    fn unsorted_folder_goes_with_undo_when_empty_and_stays_when_person_put_something_in() {
        // Case 1: empty after undo -> folder goes too.
        let mut world = World::new("arrive-unsorted-empty");
        world.come(&[chat("u1", "Loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let before = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        let uid = before["unsorted_group_id"].as_str().expect("unsorted folder created").to_string();
        let steps_before_undo = before["steps"].as_array().unwrap();
        assert_eq!(steps_before_undo[0]["says"], "xDive sorted 1 chat", "{steps_before_undo:?}");

        call(&world.state, "lists_undo", json!({}));
        let after = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        assert!(after["unsorted_group_id"].is_null(), "empty unsorted folder must go with undo: {after}");
        assert!(!after["rows"].as_array().unwrap().iter().any(|r| r["id"] == uid.as_str()), "{after}");
        assert_eq!(after["open_gap_count"], 0, "{after}");
        assert_eq!(world.places(), ["u1 -"]);

        // Case 2: person put something in it before undo -> folder stays.
        let mut world = World::new("arrive-unsorted-kept");
        world.come(&[chat("u1", "Loose thought"), chat("manual", "Mine")]);
        world.round(NOW, Ok("{\"1\": \"none\", \"2\": \"none\"}"));
        let before = call(&world.state, "lists_show", json!({ "present": ["ai:u1", "ai:manual"] }));
        let uid = before["unsorted_group_id"].as_str().expect("unsorted folder created").to_string();
        let sort_step = before["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();
        // Person moves "manual" to Films and then back into the unsorted folder, so their change stays on undo.
        call(&world.state, "lists_move", json!({ "rows": ["ai:manual"], "into": "", "present": ["ai:u1", "ai:manual"] }));
        call(&world.state, "lists_move", json!({ "rows": ["ai:manual"], "into": uid, "present": ["ai:u1", "ai:manual"] }));

        call(&world.state, "lists_undo", json!({ "step": sort_step }));
        let after = call(&world.state, "lists_show", json!({ "present": ["ai:u1", "ai:manual"] }));
        assert_eq!(after["unsorted_group_id"].as_str(), Some(uid.as_str()), "non-empty unsorted folder must stay: {after}");
        assert!(after["rows"].as_array().unwrap().iter().any(|r| r["id"] == uid.as_str()), "{after}");
        let places = world.places();
        assert!(places.contains(&"u1 -".to_string()), "{places:?}");
        assert!(places.contains(&"manual Not sorted yet".to_string()), "{places:?}");
    }

    #[test]
    fn switching_sorting_off_reports_sorting_off_and_leaves_chats_and_folder() {
        let mut world = World::new("arrive-switch-off");
        world.come(&[chat("u1", "Loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let on = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        assert_eq!(on["sorting_on"], true, "{on}");
        let uid = on["unsorted_group_id"].as_str().expect("unsorted folder").to_string();

        let (_, heard) = world.state.subscribe_ws();
        world.sorted_by(json!(false));
        let msgs: Vec<String> = heard.try_iter().collect();
        assert!(
            msgs.iter().any(|m| m.contains(GAP_DETECTED) && m.contains("\"sorting_on\":false")),
            "expected sorting_on:false broadcast, got {msgs:?}"
        );
        let off = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        assert_eq!(off["sorting_on"], false, "{off}");
        assert_eq!(off["unsorted_group_id"].as_str(), Some(uid.as_str()), "folder stays when sorting is switched off");
        assert_eq!(world.places(), ["u1 Not sorted yet"]);
    }

    #[test]
    fn undo_keeps_a_chat_the_person_moved_after_sorting() {
        let mut world = World::new("arrive-undo-moved");
        let work = call(&world.state, "lists_add", json!({ "name": "Work", "says": "Projects" }))["made"][0].clone();
        world.come(&[chat("a", "Film editing"), chat("b", "Stream setup")]);
        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"Films / Live\"}"));
        let sort_step = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();

        // Person moves "a" to Work after xDive sorted it.
        call(&world.state, "lists_move", json!({ "rows": ["ai:a"], "into": work, "present": ["ai:a", "ai:b"] }));
        call(&world.state, "lists_undo", json!({ "step": sort_step }));

        let places = world.places();
        assert!(places.contains(&"a Work".to_string()), "person's later move must stay: {places:?}");
        assert!(places.contains(&"b -".to_string()), "untouched chat must go back: {places:?}");
    }

    #[test]
    fn a_helper_goes_where_its_starter_was() {
        let mut world = World::new("arrive-helper");
        let helper = json!({ "id": "h", "canonical_key": "h", "room_id": "main", "session_title": "Look for faults", "parent": "a", "provider": "openai" });
        let passing = json!({ "id": "p", "canonical_key": "p", "room_id": "main", "session_title": "Read a file", "ephemeral": true, "provider": "claude" });
        world.come(&[chat("a", "Cut the trailer")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        // Starter already has a persisted group: non-ephemeral helper inherits it immediately without waiting 90s!
        world.come(&[chat("a", "Cut the trailer"), helper.clone(), passing.clone()]);
        world.round(NOW, Err("never asked"));
        let places = world.places();
        assert!(places.contains(&"a Films".to_string()), "{places:?}");
        assert!(places.contains(&"h Films".to_string()), "{places:?}");
        assert!(places.contains(&"p -".to_string()), "{places:?}");
        assert_eq!(world.asked(), 1);
    }

    #[test]
    fn a_closed_group_is_not_offered_and_only_a_helper_still_goes_in() {
        let mut world = World::new("arrive-closed");
        let films = Ok("{\"1\": \"Films\"}");
        world.come(&[chat("a", "Cut the trailer")]);
        world.round(NOW, films);
        let closed = world.close("Films", true);
        assert!(closed["says"].as_str().unwrap().ends_with("closed “Films” to newcomers"), "{closed}");
        assert!(call(&world.state, "lists_show", json!({}))["rows"].as_array().unwrap().iter().any(|row| row["name"] == "Films" && row["closed"] == true));
        world.come(&[chat("a", "Cut the trailer"), chat("b", "A film")]);
        world.round(NOW, films);
        assert_eq!(world.asked(), 2);
        // It named the closed one, which wasn't offered: that is no answer, and nothing moves.
        assert_eq!(world.places(), ["a Films", "b -"]);
        world.memory.unanswered.chats.values_mut().for_each(|(_, again)| *again = 0);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        assert_eq!(world.asked(), 3);
        let places = world.places();
        assert!(places.contains(&"a Films".to_string()), "{places:?}");
        assert!(places.contains(&"b Not sorted yet".to_string()), "{places:?}");
        let question = world.asked.borrow()[1].1.clone();
        assert!(question.contains("- Films / Live\n") && !question.contains("- Films:"), "{question}");
        // With all of them closed there is nothing to ask.
        world.close("Live", true);
        world.come(&[chat("b", "Another film")]);
        world.round(NOW, films);
        assert_eq!(world.asked(), 3);
        // A helper belongs to the AI that started it, even into a closed group.
        let helper = json!({ "id": "h", "canonical_key": "h", "room_id": "main", "session_title": "Look for faults", "parent": "a", "provider": "claude" });
        world.come(&[helper, chat("b", "Another film")]);
        world.round(NOW, films);
        for since in world.memory.away.values_mut() {
            *since = Instant::now().checked_sub(GONE).unwrap();
        }
        world.round(NOW, films);
        let places = world.places();
        assert!(places.contains(&"h Films".to_string()), "{places:?}");
        assert!(places.contains(&"a Films".to_string()), "{places:?}");
        assert!(places.contains(&"b Not sorted yet".to_string()), "{places:?}");
        // Opening Films asks again once (tree changed), and closing/reopening without changes doesn't ask again.
        world.close("Films", false);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        world.close("Films", true);
        world.round(NOW, films);
        world.close("Films", false);
        world.round(NOW, films);
        assert_eq!(world.asked(), 4);
    }

    #[test]
    fn a_group_that_is_closed_while_the_model_thinks_stays_closed() {
        let mut world = World::new("arrive-closing");
        world.come(&[chat("a", "Cut the trailer")]);
        let ask = |_: &Value, _: &str| {
            world.close("Films", true);
            Ok("{\"1\": \"Films\"}".to_string())
        };
        let mut memory = Memory::default();
        round(&world.state, &world.here, &|_| Some(NOW), &ask, &mut memory);
        assert_eq!(world.places(), ["a -"]);
    }

    #[test]
    fn the_program_the_person_named_is_asked_about_every_chat_and_no_other_one_ever_is() {
        let mut world = World::new("arrive-named");
        let settings = world.state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        std::fs::write(&settings, "{\"somebody_elses\": 1}").unwrap();
        let name = |world: &World, named: &str| drop(call(&world.state, "capabilities_set_preferences", json!({ (SORTED_BY): named })));
        let of_others = |title: &str| {
            let mut all = [chat("c", title), chat("d", title)];
            (all[0]["program"], all[0]["provider"], all[0]["model_provider"]) = (json!("codex"), json!("openai"), json!("openai"));
            (all[1]["program"], all[1]["provider"]) = (json!("cursor"), json!("cursor"));
            all
        };
        let who = |world: &World| world.asked.borrow().iter().map(|(program, _)| program.clone()).collect::<Vec<_>>();
        name(&world, "claude");
        world.come(&of_others("A film"));
        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"none\"}"));
        assert_eq!((who(&world), world.places()), (vec!["claude-code".to_string()], vec!["c Films".to_string(), "d Not sorted yet".into()]));
        assert!(std::fs::read_to_string(&settings).unwrap().contains("somebody_elses"));
        // It doesn't answer, it has no `ask`, there is no such program, or the settings are just being written.
        world = World::new("arrive-named-2");
        let settings = world.state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        name(&world, "claude-code");
        world.come(&of_others("A film"));
        world.round(NOW, Err("Not signed in"));
        assert_eq!(who(&world), ["claude-code"]);
        for (n, named) in ["cursor", "nobody-we-know"].iter().enumerate() {
            name(&world, named);
            world.come(&of_others(&format!("Film {n}")));
            world.round(NOW, Ok("{\"1\": \"Films\"}"));
        }
        std::fs::write(&settings, "{\"new_ais").unwrap();
        world.come(&of_others("Half a film"));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (1, vec!["c -".to_string(), "d -".into()]));
        // Nobody named: each company is asked about its own.
        std::fs::write(&settings, "{\"new_ais_are_sorted_by\": true}").unwrap();
        world.come(&of_others("A whole film"));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((who(&world), world.places()), (vec!["claude-code".to_string(), "codex".into()], vec!["c Films".to_string(), "d -".into()]));
    }

    #[test]
    fn nobody_is_asked_before_the_person_said_so() {
        let mut world = World::new("arrive-off");
        world.come(&[chat("a", "Cut the trailer")]);
        for off in [Value::Null, json!(false), json!("")] {
            world.sorted_by(off);
            world.round(NOW, Ok("{\"1\": \"Films\"}"));
            assert_eq!((world.asked(), world.memory.failed.len(), world.places()), (0, 0, vec!["a -".to_string()]));
        }
        world.sorted_by(json!(true));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (1, vec!["a Films".to_string()]));
    }

    #[test]
    fn no_ai_chooses_who_reads_the_titles() {
        let world = World::new("arrive-who-sets");
        let set = |client: Option<&str>, asked: Value| crate::socket::dispatch_op(&world.state, "capabilities_set_preferences", asked.as_object().unwrap(), client, None);
        assert!(matches!(set(Some("mcp_rust_1"), json!({ (SORTED_BY): "codex" })), Err(crate::state::ServiceError::Forbidden(_))));
        assert!(matches!(who_sorts(&world.state), Some(Sorts::EachItsOwn)));
        assert!(set(Some("mcp_rust_1"), json!({ "remember_quiet_turns": true })).is_ok());
        assert!(set(None, json!({ (SORTED_BY): "codex" })).is_ok());
        assert!(matches!(who_sorts(&world.state), Some(Sorts::Only(named)) if named == "codex"));
    }

    #[test]
    fn without_an_answer_it_waits_and_asks_again() {
        let mut world = World::new("arrive-fails");
        world.come(&[chat("a", "Cut the trailer")]);
        for answer in [Err("Not signed in"), Ok("I can't tell")] {
            world.round(NOW, answer);
            world.round(NOW, answer);
            let (_, again) = world.memory.unanswered.chats.values_mut().next().unwrap();
            assert!(*again > now_ms());
            *again = 0;
        }
        assert_eq!((world.asked(), world.places()), (2, vec!["a -".to_string()]));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!(world.places(), ["a Films"]);
    }

    #[test]
    fn only_the_company_a_chat_talks_to_is_asked() {
        let (_, programs) = wake::load_runtime_rules_and_catalog(None);
        let who = |program: &str, provider: &str, model_provider: &str| {
            let text = String::from;
            let new = New {
                list: text(""),
                key: text(""),
                key_hash: text(""),
                title: text(""),
                title_hash: text(""),
                program: text(program),
                provider: text(provider),
                model_provider: text(model_provider),
                groups: Vec::new(),
                group_tree_hash: text(""),
                from_unsorted: None,
            };
            who_answers(&programs, "", &new).map(|row| row["id"].as_str().unwrap().to_string())
        };
        assert_eq!(who("codex", "openai", "openai").as_deref(), Some("codex"));
        assert_eq!(who("claude-desktop", "claude", "").as_deref(), Some("claude-code"));
        // These two can't be asked without their tools, and a title could make them read a file.
        assert_eq!((who("antigravity", "google", "google"), who("gemini-cli", "google", "google")), (None, None));
        // Multi-provider CLIs enforce strict same-provider `only_for` boundaries.
        assert_eq!((who("codex", "openai", "somebody-else"), who("codex", "openai", "")), (None, None));
        assert_eq!((who("cursor", "cursor", ""), who("", "", "")), (None, None));
    }

    fn chats(count: usize) -> Vec<Value> {
        (0..count).map(|n| chat(&format!("n{n}"), &format!("Film {n}"))).collect()
    }

    fn all_films() -> String {
        json!((1..=IN_ONE_QUESTION).map(|n| (n.to_string(), "Films")).collect::<BTreeMap<_, _>>()).to_string()
    }

    #[test]
    fn switched_off_or_given_to_somebody_else_in_the_middle_sends_and_moves_nothing_more() {
        for (n, by_then) in [json!(false), json!("codex")].into_iter().enumerate() {
            let mut world = World::new(&format!("arrive-off-midway-{n}"));
            world.come(&chats(50));
            let asked = RefCell::new(0);
            let ask = |_: &Value, _: &str| {
                *asked.borrow_mut() += 1;
                call(&world.state, "capabilities_set_preferences", json!({ (SORTED_BY): by_then }));
                Ok(all_films())
            };
            round(&world.state, &world.here, &|_| Some(NOW), &ask, &mut world.memory);
            assert_eq!(*asked.borrow(), 1, "no title goes out after {by_then}");
            assert!(world.places().iter().all(|place| place.ends_with(" -")), "nothing moves after {by_then}: {:?}", world.places());
        }
    }

    #[test]
    fn only_an_explicit_none_says_that_a_chat_fits_nowhere() {
        let too_long = format!("{{\"1\": \"none\", \"2\": \"{}\"}}", "x".repeat(ANSWER_BYTES));
        for (n, answer) in ["{}", "{\"1\": 5}", "{\"1\": \"\"}", "{\"1\": null}", "{\"1\": \"Fillms\"}", too_long.as_str()].into_iter().enumerate() {
            let mut world = World::new(&format!("arrive-unanswered-{n}"));
            world.come(&[chat("a", "Taxes")]);
            world.round(NOW, Ok(answer));
            assert_eq!((world.places(), world.memory.open_count("ais-main")), (vec!["a -".to_string()], 0), "answer {n}");
            world.round(NOW, Ok(answer));
            assert_eq!(world.asked(), 1, "it waits before it is asked about again");
            world.memory.unanswered.chats.values_mut().for_each(|(_, again)| *again = 0);
            world.round(NOW, Ok("{\"1\": \"None.\"}"));
            assert_eq!((world.places(), world.memory.open_count("ais-main")), (vec!["a Not sorted yet".to_string()], 1), "answer {n}");
        }
    }

    #[test]
    fn one_the_person_moved_inside_not_sorted_yet_stays_there() {
        let mut world = World::new("arrive-moved-inside");
        world.come(&[chat("a", "Taxes"), chat("b", "More taxes"), chat("c", "Even more taxes")]);
        world.round(NOW, Ok("{\"1\": \"none\", \"2\": \"none\", \"3\": \"none\"}"));
        assert!(world.places().iter().all(|place| place.ends_with(" Not sorted yet")), "{:?}", world.places());
        call(&world.state, "lists_add", json!({ "name": "Money" }));
        let ask = |_: &Value, _: &str| {
            call(&world.state, "lists_move", json!({ "rows": ["ai:a"], "after": "ai:c", "present": ["ai:a", "ai:b", "ai:c"] }));
            Ok("{\"1\": \"Money\", \"2\": \"Money\", \"3\": \"Money\"}".to_string())
        };
        round(&world.state, &world.here, &|_| Some(NOW), &ask, &mut world.memory);
        let places = world.places();
        for place in ["a Not sorted yet", "b Money", "c Money"] {
            assert!(places.contains(&place.to_string()), "{place}: {places:?}");
        }
    }

    #[test]
    fn a_program_is_asked_without_tools_and_gets_its_empty_word() {
        let (_, programs) = wake::load_runtime_rules_and_catalog(None);
        let can_be_asked: BTreeSet<&str> = programs.iter().filter(|row| row["ask"]["cmd"].is_array()).filter_map(|row| row["id"].as_str()).collect();
        assert_eq!(can_be_asked, BTreeSet::from(["claude-code", "codex"]), "another one only with proof that it has no tool for this question");
        let claude = asked_with(programs.iter().find(|row| row["id"] == "claude-code").unwrap());
        let at = claude.iter().position(|word| word == "--tools").unwrap();
        assert_eq!(claude[at + 1..at + 3], ["", "--model"], "{claude:?}");
        let codex = asked_with(programs.iter().find(|row| row["id"] == "codex").unwrap());
        assert!(codex.windows(2).any(|words| words == ["--disable", "shell_tool"]), "{codex:?}");
    }

    #[test]
    fn a_program_that_keeps_failing_is_left_alone_until_the_person_chooses_anew() {
        let mut world = World::new("arrive-gives-up");
        world.come(&chats(70));
        world.round(NOW, Err("Not signed in"));
        assert_eq!(world.asked(), 1, "one failure is enough for a round");
        for _ in 0..30 {
            world.memory.unanswered.chats.values_mut().for_each(|(_, again)| *again = 0);
            world.round(NOW, Err("Not signed in"));
        }
        assert_eq!(world.asked(), TRIES_FOR_A_CHAT);
        // It is still so after a restart.
        world.memory = Memory::read(&world.state);
        world.memory.unanswered.chats.values_mut().for_each(|(_, again)| *again = 0);
        world.round(NOW, Err("Not signed in"));
        assert_eq!(world.asked(), TRIES_FOR_A_CHAT);
        let kept = std::fs::read_to_string(world.state.data_dir_resolved().join(UNANSWERED)).unwrap();
        assert!(!kept.contains("Film"), "no title is kept");
        // Off and on again: every chat has its tries again.
        world.sorted_by(json!(false));
        world.round(NOW, Err("nobody may be asked"));
        assert_eq!(world.asked(), TRIES_FOR_A_CHAT);
        world.sorted_by(json!(true));
        world.round(NOW, Ok(&all_films()));
        assert!(world.places().iter().any(|place| place.ends_with(" Films")));
    }

    #[test]
    fn an_answer_that_couldnt_be_saved_goes_when_the_person_chooses_somebody_else() {
        let mut world = World::new("arrive-kept-answer");
        let lists = world.state.data_dir_resolved().join(FILE);
        exec_sql_for_test(&lists, "CREATE TRIGGER fail_steps BEFORE INSERT ON steps BEGIN SELECT RAISE(FAIL, 'blocked for test'); END;");
        world.come(&[chat("a", "Film A")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        exec_sql_for_test(&lists, "DROP TRIGGER fail_steps;");
        world.memory.pending.values_mut().for_each(|kept| kept.retry_at = Instant::now());
        world.sorted_by(json!("codex"));
        world.round(NOW, Ok("{\"1\": \"Films / Live\"}"));
        assert_eq!((world.asked(), world.places()), (2, vec!["a Live".to_string()]));
    }

    #[test]
    fn switching_on_with_many_old_chats_asks_only_so_much_in_a_round() {
        let mut world = World::new("arrive-many");
        world.come(&chats(100));
        for _ in 0..5 {
            world.round(NOW, Ok(&all_films()));
        }
        assert_eq!(world.asked(), QUESTIONS_IN_A_ROUND);
        assert_eq!(world.places().iter().filter(|place| place.ends_with(" Films")).count(), QUESTIONS_IN_A_ROUND * IN_ONE_QUESTION);
        world.memory.resting.clear();
        world.round(NOW, Ok(&all_films()));
        assert_eq!((world.asked(), world.places().iter().filter(|place| place.ends_with(" Films")).count()), (5, 100));
    }

    #[test]
    fn a_groups_id_says_when_it_was_made() {
        assert_eq!(made_ms(&format!("g{:x}-0", 1_700_000_000_123_456_i64)), Some(1_700_000_000_123));
        assert_eq!((made_ms("films"), made_ms("g-1"), made_ms("")), (None, None, None));
    }

    #[test]
    fn unreadable_gaps_and_answered_files_are_kept_aside_not_treated_as_empty() {
        let world = World::new("arrive-corrupt-files");
        let dir = world.state.data_dir_resolved();

        // Missing files simply read as empty without creating backup files.
        let clean = Memory::read(&world.state);
        assert!(clean.gaps.is_empty());
        assert!(clean.answered.is_empty());
        let entries_clean: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
            .collect();
        assert!(!entries_clean.iter().any(|n| n.starts_with(GAPS) || n.starts_with(ANSWERED)), "{entries_clean:?}");

        // Existing unreadable files must be preserved beside under another name, never silently treated as empty.
        let corrupt_gaps = "{not valid json for gaps";
        let corrupt_answered = "{not valid json for answered";
        std::fs::write(dir.join(GAPS), corrupt_gaps).unwrap();
        std::fs::write(dir.join(ANSWERED), corrupt_answered).unwrap();

        let mut memory = Memory::read(&world.state);
        assert!(memory.gaps.is_empty());
        assert!(memory.answered.is_empty());

        let entries: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
            .collect();
        let kept_gaps = entries
            .iter()
            .find(|n| n.starts_with(GAPS) && n.as_str() != GAPS)
            .unwrap_or_else(|| panic!("expected corrupt {GAPS} kept beside under another name, got {entries:?}"));
        let kept_answered = entries
            .iter()
            .find(|n| n.starts_with(ANSWERED) && n.as_str() != ANSWERED)
            .unwrap_or_else(|| panic!("expected corrupt {ANSWERED} kept beside under another name, got {entries:?}"));
        assert_eq!(std::fs::read_to_string(dir.join(kept_gaps)).unwrap(), corrupt_gaps);
        assert_eq!(std::fs::read_to_string(dir.join(kept_answered)).unwrap(), corrupt_answered);

        // Atomic saves leave no temporary files behind and keep the preserved backups untouched.
        memory.was_answered(&world.state, vec![content_identity(b"q1")]);
        let entries_after: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
            .collect();
        assert!(!entries_after.iter().any(|n| n.ends_with(".tmp")), "leftover temp file: {entries_after:?}");
        assert_eq!(std::fs::read_to_string(dir.join(kept_gaps)).unwrap(), corrupt_gaps);
        assert_eq!(std::fs::read_to_string(dir.join(kept_answered)).unwrap(), corrupt_answered);
    }

    #[test]
    fn unsorted_folder_is_tracked_by_kept_id_never_by_name() {
        // 1. A person's own folder with the same name isn't taken as the system holding folder.
        let mut world = World::new("arrive-kept-id-own");
        let own_id = call(&world.state, "lists_add", json!({ "name": "Not sorted yet", "says": "My personal scratch folder" }))["made"][0]
            .as_str()
            .unwrap()
            .to_string();
        let show_before = call(&world.state, "lists_show", json!({}));
        assert!(
            show_before["unsorted_group_id"].is_null(),
            "person's own folder named 'Not sorted yet' must not be taken: {show_before}"
        );
        world.come(&[chat("u1", "Loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let q1 = world.asked.borrow()[0].1.clone();
        assert!(q1.contains("- Not sorted yet: My personal scratch folder\n"), "person's folder should stay a candidate: {q1}");

        let show_after = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        let sys_id = show_after["unsorted_group_id"]
            .as_str()
            .expect("system unsorted folder should have a kept id")
            .to_string();
        assert_ne!(sys_id, own_id, "system folder must be distinct from the person's own folder");
        let u1_parent = show_after["rows"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["key"] == "ai:u1")
            .unwrap()["parent"]
            .as_str()
            .unwrap();
        assert_eq!(u1_parent, sys_id);

        // 2. A renamed system folder stays the one.
        call(&world.state, "lists_name", json!({ "row": sys_id, "name": "Holding Pen" }));
        let show_renamed = call(&world.state, "lists_show", json!({ "present": ["ai:u1"] }));
        assert_eq!(show_renamed["unsorted_group_id"].as_str(), Some(sys_id.as_str()));
        let gaps_renamed = call(&world.state, "lists_gaps", json!({}));
        assert_eq!(gaps_renamed["unsorted_group_id"].as_str(), Some(sys_id.as_str()));

        world.come(&[chat("u1", "Loose thought"), chat("u2", "Another loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let q2 = world.asked.borrow()[1].1.clone();
        assert!(!q2.contains("Holding Pen"), "renamed system folder must stay excluded from candidates: {q2}");
        let show_u2 = call(&world.state, "lists_show", json!({ "present": ["ai:u1", "ai:u2"] }));
        let u2_parent = show_u2["rows"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["key"] == "ai:u2")
            .unwrap()["parent"]
            .as_str()
            .unwrap();
        assert_eq!(u2_parent, sys_id, "second unmatched chat must reuse renamed system folder by id");

        // 3. A deleted system folder is made again only when a chat needs it.
        call(&world.state, "lists_remove", json!({ "row": sys_id }));
        let show_deleted = call(&world.state, "lists_show", json!({}));
        assert!(show_deleted["unsorted_group_id"].is_null(), "deleted folder must not be recreated by show");
        world.come(&[chat("m1", "Trailer cut")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        let show_matched = call(&world.state, "lists_show", json!({ "present": ["ai:m1"] }));
        assert!(show_matched["unsorted_group_id"].is_null(), "matching chat must not recreate deleted folder");
        world.come(&[chat("m1", "Trailer cut"), chat("m2", "Unmatched topic")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let show_remade = call(&world.state, "lists_show", json!({ "present": ["ai:m1", "ai:m2"] }));
        let remade_id = show_remade["unsorted_group_id"]
            .as_str()
            .expect("unmatched chat must recreate unsorted folder");
        assert_ne!(remade_id, own_id);
    }

    fn exec_sql_for_test(path: &Path, sql: &str) {
        use std::ffi::{c_char, c_int, c_void, CString};
        #[link(name = "sqlite3")]
        extern "C" {
            fn sqlite3_open_v2(name: *const c_char, db: *mut *mut c_void, flags: c_int, vfs: *const c_char) -> c_int;
            fn sqlite3_exec(db: *mut c_void, sql: *const c_char, cb: *const c_void, arg: *mut c_void, err: *mut *mut c_char) -> c_int;
            fn sqlite3_close(db: *mut c_void) -> c_int;
        }
        let c_path = CString::new(path.to_str().unwrap()).unwrap();
        let c_sql = CString::new(sql).unwrap();
        let mut db: *mut c_void = std::ptr::null_mut();
        unsafe {
            assert_eq!(sqlite3_open_v2(c_path.as_ptr(), &mut db, 2, std::ptr::null()), 0);
            assert_eq!(sqlite3_exec(db, c_sql.as_ptr(), std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut()), 0);
            assert_eq!(sqlite3_close(db), 0);
        }
    }

    #[test]
    fn undo_and_redo_take_back_helpers_that_followed_and_remove_empty_unsorted_folder() {
        let mut world = World::new("arrive-helpers-undo-redo");
        world.come(&[chat("a", "Loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let after_sort = call(&world.state, "lists_show", json!({ "present": ["ai:a"] }));
        let uid = after_sort["unsorted_group_id"].as_str().expect("unsorted folder").to_string();
        let sort_step = after_sort["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();
        assert_eq!(after_sort["steps"][0]["says"], "xDive sorted 1 chat");

        let h1 = json!({ "id": "h1", "canonical_key": "h1", "room_id": "main", "session_title": "First helper", "parent": "a", "provider": "claude" });
        let h2 = json!({ "id": "h2", "canonical_key": "h2", "room_id": "main", "session_title": "Second helper", "parent": "a", "provider": "claude" });
        world.come(&[chat("a", "Loose thought"), h1, h2]);
        world.round(NOW, Err("never asked"));

        let places = world.places();
        assert!(places.contains(&"a Not sorted yet".to_string()), "{places:?}");
        assert!(places.contains(&"h1 Not sorted yet".to_string()), "{places:?}");
        assert!(places.contains(&"h2 Not sorted yet".to_string()), "{places:?}");
        let steps = call(&world.state, "lists_show", json!({ "present": ["ai:a", "ai:h1", "ai:h2"] }))["steps"].take();
        assert_eq!(steps[0]["step"].as_i64(), Some(sort_step), "helpers must join the starter's step");
        assert_eq!(steps[0]["says"], "xDive sorted 1 chat", "step words must count only sorted chats, not helpers");

        // One Undo takes back starter and both helpers, and removes the empty "Not sorted yet" folder.
        call(&world.state, "lists_undo", json!({ "step": sort_step }));
        let undone = call(&world.state, "lists_show", json!({ "present": ["ai:a", "ai:h1", "ai:h2"] }));
        assert!(undone["unsorted_group_id"].is_null(), "empty unsorted folder must go with undo: {undone}");
        assert!(!undone["rows"].as_array().unwrap().iter().any(|r| r["id"] == uid.as_str()), "{undone}");
        assert_eq!(undone["open_gap_count"], 0, "{undone}");
        let places_undone = world.places();
        assert!(places_undone.contains(&"a -".to_string()), "{places_undone:?}");
        assert!(places_undone.contains(&"h1 -".to_string()), "{places_undone:?}");
        assert!(places_undone.contains(&"h2 -".to_string()), "{places_undone:?}");

        // Redo restores all three and the holding folder.
        call(&world.state, "lists_redo", json!({ "step": sort_step }));
        let redone = call(&world.state, "lists_show", json!({ "present": ["ai:a", "ai:h1", "ai:h2"] }));
        assert_eq!(redone["unsorted_group_id"].as_str(), Some(uid.as_str()), "{redone}");
        let places_redone = world.places();
        assert!(places_redone.contains(&"a Not sorted yet".to_string()), "{places_redone:?}");
        assert!(places_redone.contains(&"h1 Not sorted yet".to_string()), "{places_redone:?}");
        assert!(places_redone.contains(&"h2 Not sorted yet".to_string()), "{places_redone:?}");
    }

    #[test]
    fn undo_keeps_a_helper_the_person_moved_and_a_helper_of_a_person_placed_chat() {
        let mut world = World::new("arrive-helpers-person");
        let work = call(&world.state, "lists_add", json!({ "name": "Work", "says": "Projects" }))["made"][0].clone();
        let shown0 = call(&world.state, "lists_show", json!({}))["rows"].take();
        let films = shown0.as_array().unwrap().iter().find(|r| r["name"] == "Films").unwrap()["id"].clone();

        // Person places chat p in Films.
        call(&world.state, "lists_move", json!({ "rows": ["ai:p"], "into": films, "present": ["ai:p", "ai:a"] }));

        // xDive sorts chat a into Films.
        world.come(&[chat("p", "My film"), chat("a", "Trailer cut")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        let sort_step = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();

        let h_moved = json!({ "id": "h_moved", "canonical_key": "h_moved", "room_id": "main", "session_title": "Moved helper", "parent": "a", "provider": "claude" });
        let h_pinned = json!({ "id": "h_pinned", "canonical_key": "h_pinned", "room_id": "main", "session_title": "Pinned helper", "parent": "a", "provider": "claude" });
        let h_untouched = json!({ "id": "h_untouched", "canonical_key": "h_untouched", "room_id": "main", "session_title": "Plain helper", "parent": "a", "provider": "claude" });
        let h_person = json!({ "id": "h_person", "canonical_key": "h_person", "room_id": "main", "session_title": "Person starter helper", "parent": "p", "provider": "claude" });
        world.come(&[chat("p", "My film"), chat("a", "Trailer cut"), h_moved, h_pinned, h_untouched, h_person]);
        world.round(NOW, Err("never asked"));

        let present = json!(["ai:p", "ai:a", "ai:h_moved", "ai:h_pinned", "ai:h_untouched", "ai:h_person"]);
        call(&world.state, "lists_move", json!({ "rows": ["ai:h_moved"], "into": work, "present": present }));
        call(&world.state, "lists_pin", json!({ "rows": ["ai:h_pinned"], "present": present }));

        call(&world.state, "lists_undo", json!({ "step": sort_step }));
        let places = world.places();
        assert!(places.contains(&"a -".to_string()), "{places:?}");
        assert!(places.contains(&"h_untouched -".to_string()), "{places:?}");
        assert!(places.contains(&"h_moved Work".to_string()), "{places:?}");
        assert!(places.contains(&"h_pinned Films".to_string()), "{places:?}");
        assert!(places.contains(&"p Films".to_string()), "{places:?}");
        assert!(places.contains(&"h_person Films".to_string()), "{places:?}");
    }

    #[test]
    fn a_helper_that_comes_after_undo_is_neither_asked_about_nor_placed() {
        let mut world = World::new("arrive-helper-after-undo");
        world.come(&[chat("a", "Trailer cut")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        let h_before = json!({ "id": "h_before", "canonical_key": "h_before", "room_id": "main", "session_title": "Early helper", "parent": "a", "provider": "claude" });
        world.come(&[chat("a", "Trailer cut"), h_before.clone()]);
        world.round(NOW, Err("never asked"));

        call(&world.state, "lists_undo", json!({}));

        let h_late = json!({ "id": "h_late", "canonical_key": "h_late", "room_id": "main", "session_title": "Late helper", "parent": "a", "provider": "claude" });
        let h_child = json!({ "id": "h_child", "canonical_key": "h_child", "room_id": "main", "session_title": "Child of early helper", "parent": "h_before", "provider": "claude" });
        world.come(&[chat("a", "Trailer cut"), h_before, h_late, h_child]);
        world.memory = Memory::read(&world.state);
        world.round(NOW, Err("never asked"));
        assert_eq!(world.asked(), 1);
        let places = world.places();
        assert!(places.contains(&"a -".to_string()), "{places:?}");
        assert!(places.contains(&"h_before -".to_string()), "{places:?}");
        assert!(places.contains(&"h_late -".to_string()), "{places:?}");
        assert!(places.contains(&"h_child -".to_string()), "{places:?}");
    }

    #[test]
    fn one_gone_chat_does_not_stop_the_rest_of_the_round() {
        let mut world = World::new("arrive-one-gone");
        world.come(&[chat("a", "Film A"), chat("b", "Film B"), chat("c", "Film C")]);
        let shown = call(&world.state, "lists_show", json!({}))["rows"].take();
        let films = shown.as_array().unwrap().iter().find(|r| r["name"] == "Films").unwrap()["id"].as_str().unwrap().to_string();
        let (imm, del, new_chats, _) = {
            let mut held = world.state.lists.lock().unwrap();
            let open = opened(&world.state, &mut held).unwrap();
            without_a_place(&open.lists, &world.here, &|_| Some(NOW), &same_ai(&world.state), &world.memory, &BTreeMap::new(), &BTreeMap::new())
        };
        assert!(imm.is_empty() && del.is_empty() && new_chats.len() == 3);
        let asks = |new: &New| content_identity(format!("{}\n{}\n{}\n{}", new.list, new.key, new.title, in_words(&new.groups)).as_bytes());
        let plan = RoundPlan {
            matched: new_chats
                .iter()
                .map(|new| PlannedMatch {
                    goes: Goes {
                        list: "ais-main".to_string(),
                        key: new.key.clone(),
                        group: films.clone(),
                        from_unsorted: None,
                        starter: None,
                    },
                    ask_hash: asks(new),
                    key_hash: new.key_hash.clone(),
                    group_called: "Films".to_string(),
                })
                .collect(),
            unmatched: Vec::new(),
        };
        // Chat "b" closes while the AI is thinking.
        let here_without_b = there(&json!([chat("a", "Film A"), chat("c", "Film C")]));
        world.here = there(&json!([chat("a", "Film A"), chat("c", "Film C")]));
        let _ = apply_round_plan(&world.state, &here_without_b, "ais-main", plan, &mut world.memory);

        let places = world.places();
        assert!(places.contains(&"a Films".to_string()), "a must be sorted: {places:?}");
        assert!(places.contains(&"c Films".to_string()), "c must be sorted: {places:?}");
        assert!(!places.iter().any(|p| p.starts_with("b ")), "gone chat b must be left out: {places:?}");
        // Answered hashes were persisted so the remaining chats are not asked again.
        world.round(NOW, Err("must not ask again"));
        assert_eq!(world.asked(), 0);
    }

    #[test]
    fn saving_failure_keeps_questions_within_waiting_times_over_hundred_rounds() {
        let mut world = World::new("arrive-save-fail");
        let db_path = world.state.data_dir_resolved().join(FILE);
        exec_sql_for_test(&db_path, "CREATE TRIGGER fail_steps BEFORE INSERT ON steps BEGIN SELECT RAISE(FAIL, 'blocked for test'); END;");

        world.come(&[chat("a", "Film A")]);
        for _ in 0..100 {
            world.round(NOW, Ok("{\"1\": \"Films\"}"));
        }
        assert!(world.asked() <= 1, "expected at most 1 question over 100 rounds while saving fails, asked {}", world.asked());
        assert_eq!(world.places(), ["a -"]);

        // Once saving works again, the kept answer is applied without asking the AI a second time.
        assert_eq!(world.memory.pending.len(), 1);
        assert!(world.memory.pending.values().all(|p| p.retry_at > Instant::now()));
        exec_sql_for_test(&db_path, "DROP TRIGGER fail_steps;");
        for pending in world.memory.pending.values_mut() {
            pending.retry_at = Instant::now();
        }
        world.round(NOW, Err("must not ask again"));
        assert_eq!(world.asked(), 1, "must not ask the AI twice for an answer we already have");
        assert_eq!(world.places(), ["a Films"]);
        assert!(world.memory.pending.is_empty());
    }

    #[test]
    fn undone_unmatched_chat_does_not_record_gap_or_empty_folder() {
        // Case 1: only unmatched chat is gone while thinking -> no step written, no empty folder, no open gap.
        let mut world = World::new("arrive-no-empty-unsorted");
        world.come(&[chat("u1", "Loose thought")]);
        let (_, _, new_chats, _) = {
            let mut held = world.state.lists.lock().unwrap();
            let open = opened(&world.state, &mut held).unwrap();
            without_a_place(&open.lists, &world.here, &|_| Some(NOW), &same_ai(&world.state), &world.memory, &BTreeMap::new(), &BTreeMap::new())
        };
        let asks = |new: &New| content_identity(format!("{}\n{}\n{}\n{}", new.list, new.key, new.title, in_words(&new.groups)).as_bytes());
        let dedupe_of = |new: &New| content_identity(format!("{}|{}|{}|{}", new.list, new.key_hash, new.title_hash, new.group_tree_hash).as_bytes());
        let steps_before = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap().len();
        let plan = RoundPlan {
            matched: Vec::new(),
            unmatched: vec![RoundUnmatched {
                ask_hash: asks(&new_chats[0]),
                dedupe_key: dedupe_of(&new_chats[0]),
                new: new_chats[0].clone(),
                outcome_code: "GAP_NO_MATCH",
                ambiguous_candidates: Vec::new(),
            }],
        };
        world.here = Vec::new();
        assert!(apply_round_plan(&world.state, &world.here, "ais-main", plan, &mut world.memory).is_ok());
        let after = call(&world.state, "lists_show", json!({}));
        assert!(after["unsorted_group_id"].is_null(), "must not leave empty unsorted folder: {after}");
        assert_eq!(after["open_gap_count"], 0, "must not record gap for gone chat: {after}");
        assert_eq!(after["steps"].as_array().unwrap().len(), steps_before, "must not write 'sorted 0 chats' step: {after}");

        // Case 2: queued unmatched chat is undone while the AI is thinking -> gap stays undone, not reopened.
        let mut world = World::new("arrive-undone-while-thinking");
        world.come(&[chat("u2", "Loose thought")]);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        let sort_step = call(&world.state, "lists_show", json!({}))["steps"].as_array().unwrap()[0]["step"].as_i64().unwrap();
        let unsorted_ids = read_unsorted_folders(&world.state);
        let (_, _, new_chats, _) = {
            let mut held = world.state.lists.lock().unwrap();
            let open = opened(&world.state, &mut held).unwrap();
            without_a_place(&open.lists, &world.here, &|_| Some(NOW), &same_ai(&world.state), &world.memory, &unsorted_ids, &BTreeMap::new())
        };
        assert_eq!(new_chats.len(), 1);
        assert!(new_chats[0].from_unsorted.is_some(), "u2 must be queued from the unsorted folder");
        let plan = RoundPlan {
            matched: Vec::new(),
            unmatched: vec![RoundUnmatched {
                ask_hash: asks(&new_chats[0]),
                dedupe_key: dedupe_of(&new_chats[0]),
                new: new_chats[0].clone(),
                outcome_code: "GAP_NO_MATCH",
                ambiguous_candidates: Vec::new(),
            }],
        };
        call(&world.state, "lists_undo", json!({ "step": sort_step }));
        world.memory.gaps = read_gaps(&world.state);
        assert!(apply_round_plan(&world.state, &world.here, "ais-main", plan, &mut world.memory).is_ok());
        let after = call(&world.state, "lists_show", json!({ "present": ["ai:u2"] }));
        assert_eq!(after["open_gap_count"], 0, "undone chat must not reopen an open gap: {after}");
        assert!(after["unsorted_group_id"].is_null(), "{after}");
        assert_eq!(world.places(), ["u2 -"]);
    }
}
