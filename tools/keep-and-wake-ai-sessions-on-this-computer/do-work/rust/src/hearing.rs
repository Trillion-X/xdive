//! Deterministic Listener Presence, Targeting, Shared-Thread Deduplication, and
//! Anonymous-MCP Fallback Policy Engine. Zero hardcoded actor names or network deps.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Mutex, OnceLock};

pub const DEFAULT_TTL_S: f64 = 600.0;
pub const DEFAULT_CONVERSATION_S: f64 = 180.0;
pub const MAX_NAME_CHARS: usize = 64;
pub const MAX_CLIENT_CHARS: usize = 128;

pub const DEFAULT_SESSION_ID_KEYS: &[&str] = &[
    "CLAUDE_CODE_SESSION_ID",
    "T3CODE_THREAD_ID",
    "CODEX_SESSION_ID",
    "AGY_CONVERSATION_ID",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ListenerRecord {
    pub client: String,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub chosen: Option<String>,
    #[serde(default)]
    pub given: Option<String>,
    #[serde(default)]
    pub active: f64,
    #[serde(default)]
    pub listens: bool,
    #[serde(default)]
    pub waiting: i64,
    #[serde(default)]
    pub where_map: BTreeMap<String, String>,
    #[serde(default)]
    pub present: i64,
    #[serde(default)]
    pub can_wake: bool,
    #[serde(default)]
    pub has_heard: bool,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub ephemeral: bool,
    #[serde(default)]
    pub working_on: Option<String>,
    #[serde(default)]
    pub seq: u64,
}

impl ListenerRecord {
    pub fn effective_name(&self) -> Option<&str> {
        self.given
            .as_deref()
            .filter(|s| !s.is_empty())
            .or_else(|| self.chosen.as_deref().filter(|s| !s.is_empty()))
    }

    pub fn base_client(&self) -> &str {
        self.client.split('#').next().unwrap_or(&self.client)
    }
}

pub fn clean_name(raw: Option<&str>, what: &str) -> Result<Option<String>, String> {
    let Some(s) = raw else {
        return Ok(None);
    };
    if s.chars().count() > MAX_NAME_CHARS {
        return Err(format!("{what} must be text of at most {MAX_NAME_CHARS} characters"));
    }
    let trimmed = s.trim();
    if trimmed.is_empty() {
        Ok(None)
    } else {
        Ok(Some(trimmed.to_string()))
    }
}

pub fn listener_id(client: &str, name: Option<&str>) -> String {
    match name {
        Some(n) if !n.is_empty() => format!("{client}#{}", n.to_lowercase()),
        _ => client.to_string(),
    }
}

pub fn is_anonymous_mcp_id(s: &str) -> bool {
    let trimmed = s.trim();
    let Some(rest) = trimmed
        .strip_prefix("mcp_")
        .or_else(|| trimmed.strip_prefix("MCP_"))
        .or_else(|| {
            if trimmed.len() >= 4 && trimmed[..4].eq_ignore_ascii_case("mcp_") {
                Some(&trimmed[4..])
            } else {
                None
            }
        })
    else {
        return false;
    };
    rest.len() >= 8 && rest.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn is_anonymous_mcp_listener(l: &ListenerRecord) -> bool {
    let has_explicit_name = l
        .effective_name()
        .map(|n| !n.trim().is_empty() && !is_anonymous_mcp_id(n))
        .unwrap_or(false);
    if has_explicit_name {
        return false;
    }
    is_anonymous_mcp_id(&l.client)
        || l.effective_name().map(is_anonymous_mcp_id).unwrap_or(false)
}

pub fn seat_key(l: &ListenerRecord, session_id_keys: &[String]) -> String {
    if !l.where_map.is_empty() {
        if session_id_keys.is_empty() {
            for k in DEFAULT_SESSION_ID_KEYS {
                if let Some(v) = l.where_map.get(*k) {
                    if !v.is_empty() {
                        return format!("session:{v}");
                    }
                }
            }
        } else {
            for k in session_id_keys {
                if let Some(v) = l.where_map.get(k) {
                    if !v.is_empty() {
                        return format!("session:{v}");
                    }
                }
            }
        }
        // BTreeMap serializes keys in sorted order matching Python json.dumps(..., sort_keys=True)
        let mut parts = Vec::with_capacity(l.where_map.len());
        for (k, v) in &l.where_map {
            let kj = serde_json::to_string(k).unwrap_or_default();
            let vj = serde_json::to_string(v).unwrap_or_default();
            parts.push(format!("{kj}: {vj}"));
        }
        return format!("chat:{{{}}}", parts.join(", "));
    }
    format!("client:{}", l.base_client())
}

/// Extract contiguous alphanumeric word tokens matching Python `re.findall(r"[^\W_]+", name)`.
fn name_words(name: &str) -> Vec<Vec<char>> {
    let mut words = Vec::new();
    let mut cur: Vec<char> = Vec::new();
    for ch in name.chars() {
        if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                cur.push(lc);
            }
        } else if !cur.is_empty() {
            words.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        words.push(cur);
    }
    words
}

/// Match `name` in `text` using the exact semantics of:
/// `r"(?<![^\W_])" + r"[\s\-_]*".join(words) + r"(?![^\W_])"` (case-insensitive).
/// Returns earliest char offset in `text` if matched.
pub fn find_name_match(name: &str, text: &str) -> Option<usize> {
    let words = name_words(name);
    if words.is_empty() {
        return None;
    }
    // Map each lowercase char back to original char index for exact char-offset parity.
    let orig_chars: Vec<char> = text.chars().collect();
    let mut lower_chars: Vec<char> = Vec::with_capacity(orig_chars.len());
    let mut lower_to_orig: Vec<usize> = Vec::with_capacity(orig_chars.len());
    for (orig_idx, &ch) in orig_chars.iter().enumerate() {
        for lc in ch.to_lowercase() {
            lower_chars.push(lc);
            lower_to_orig.push(orig_idx);
        }
    }

    let n = lower_chars.len();
    for i in 0..n {
        // Left boundary: (?<![^\W_])
        if i > 0 && lower_chars[i - 1].is_alphanumeric() {
            continue;
        }
        let mut pos = i;
        let mut matched_all = true;
        for (wi, w) in words.iter().enumerate() {
            if wi > 0 {
                while pos < n && (lower_chars[pos].is_whitespace() || lower_chars[pos] == '-' || lower_chars[pos] == '_')
                {
                    pos += 1;
                }
            }
            if pos + w.len() > n {
                matched_all = false;
                break;
            }
            if lower_chars[pos..pos + w.len()] != w[..] {
                matched_all = false;
                break;
            }
            pos += w.len();
        }
        if matched_all {
            // Right boundary: (?![^\W_])
            if pos == n || !lower_chars[pos].is_alphanumeric() {
                return Some(lower_to_orig[i]);
            }
        }
    }
    None
}

// ------------------------------------------------------------------ Presence & Roster Logic

pub fn is_held(l: &ListenerRecord, by_client: &HashMap<&str, &ListenerRecord>) -> bool {
    let base = l.base_client();
    by_client.get(base).map(|c| c.present > 0).unwrap_or(false)
}

pub fn is_present(
    l: &ListenerRecord,
    by_client: &HashMap<&str, &ListenerRecord>,
    now_s: f64,
    ttl_s: f64,
) -> bool {
    (now_s - l.active) <= ttl_s || l.waiting > 0 || is_held(l, by_client)
}

pub fn compute_active_listeners(
    listeners: &[ListenerRecord],
    now_s: f64,
    ttl_s: f64,
    session_id_keys: &[String],
) -> (Vec<ListenerRecord>, Vec<Value>) {
    let by_client: HashMap<&str, &ListenerRecord> =
        listeners.iter().map(|l| (l.client.as_str(), l)).collect();

    let mut present_agents: Vec<Value> = Vec::new();
    let mut alive_raw: Vec<&ListenerRecord> = Vec::new();

    for l in listeners {
        let pres = is_present(l, &by_client, now_s, ttl_s);
        if pres {
            present_agents.push(json!({
                "id": l.client,
                "name": l.effective_name(),
                "kind": l.kind,
                "listening": l.waiting > 0,
                "seat_key": seat_key(l, session_id_keys),
            }));
            if l.listens || (is_held(l, &by_client) && l.can_wake) {
                alive_raw.push(l);
            }
        }
    }

    let named_bases: HashSet<&str> = alive_raw
        .iter()
        .filter(|x| x.client.contains('#'))
        .map(|x| x.base_client())
        .collect();

    let alive: Vec<ListenerRecord> = alive_raw
        .into_iter()
        .filter(|x| x.listens || !named_bases.contains(x.client.as_str()))
        .cloned()
        .collect();

    (alive, present_agents)
}

pub fn compute_agent_of<'a>(listeners: &'a [ListenerRecord], client: &str) -> Option<&'a ListenerRecord> {
    let prefix = format!("{client}#");
    let mut best: Option<&ListenerRecord> = None;
    for l in listeners {
        if l.client == client || l.client.starts_with(&prefix) {
            match best {
                None => best = Some(l),
                Some(b) => {
                    if (l.listens, l.active) > (b.listens, b.active) {
                        best = Some(l);
                    }
                }
            }
        }
    }
    best
}

/// Deduplicate listeners sharing the exact same underlying session/thread key
/// (e.g., a named worker and an anonymous `mcp_<hex>` socket sharing one session key).
pub fn dedupe_shared_thread_listeners(
    listeners: &[ListenerRecord],
    session_id_keys: &[String],
) -> (Vec<ListenerRecord>, Vec<String>) {
    let mut best_for_session: HashMap<String, usize> = HashMap::new();
    let mut keys_per_idx: Vec<Option<String>> = Vec::with_capacity(listeners.len());

    let priority_of = |l: &ListenerRecord| -> (bool, bool, bool, i64) {
        let named = l.effective_name().is_some() && !is_anonymous_mcp_listener(l);
        (named, l.listens, l.waiting > 0, (l.active * 1000.0) as i64)
    };

    for (idx, l) in listeners.iter().enumerate() {
        let skey = seat_key(l, session_id_keys);
        if skey.starts_with("session:") {
            keys_per_idx.push(Some(skey.clone()));
            match best_for_session.get(&skey).copied() {
                None => {
                    best_for_session.insert(skey, idx);
                }
                Some(prev_idx) => {
                    if priority_of(l) > priority_of(&listeners[prev_idx]) {
                        best_for_session.insert(skey, idx);
                    }
                }
            }
        } else {
            keys_per_idx.push(None);
        }
    }

    let mut kept = Vec::with_capacity(listeners.len());
    let mut dropped = Vec::new();
    for (idx, l) in listeners.iter().enumerate() {
        if let Some(ref skey) = keys_per_idx[idx] {
            if best_for_session.get(skey).copied() == Some(idx) {
                kept.push(l.clone());
            } else {
                dropped.push(l.client.clone());
            }
        } else {
            kept.push(l.clone());
        }
    }
    (kept, dropped)
}

/// Apply anonymous MCP fallback policy (`fallback_only` | `never` | `allow`).
/// Under `fallback_only`, passive unnamed `mcp_<hex>` listeners are excluded whenever
/// at least one named listener exists, but kept as fallback when they are the only listener(s).
pub fn apply_anonymous_mcp_policy(
    listeners: &[ListenerRecord],
    policy: &str,
) -> (Vec<ListenerRecord>, Vec<String>, bool) {
    let norm = policy.trim().to_lowercase();
    if norm == "allow" {
        return (listeners.to_vec(), Vec::new(), false);
    }
    let mut non_anon = Vec::new();
    let mut anon = Vec::new();
    for l in listeners {
        if is_anonymous_mcp_listener(l) {
            anon.push(l.clone());
        } else {
            non_anon.push(l.clone());
        }
    }
    if norm == "never" {
        let dropped: Vec<String> = anon.into_iter().map(|l| l.client).collect();
        return (non_anon, dropped, false);
    }
    // Default: "fallback_only"
    if !non_anon.is_empty() {
        let dropped: Vec<String> = anon.into_iter().map(|l| l.client).collect();
        (non_anon, dropped, false)
    } else {
        let used_fallback = !anon.is_empty();
        (anon, Vec::new(), used_fallback)
    }
}

/// Core utterance target selection combining:
/// 1. `which_one` ambiguity check
/// 2. Earliest-and-longest word-boundary name match
/// 3. `named_only` gate
/// 4. Active conversation stickiness (`CONVERSATION_S`)
/// 5. Waiting-first / most-recently-active fallback
/// 6. Optional multi-target + shared-thread dedupe + anonymous-MCP fallback policy
pub fn select_targets_for_utterance(
    listeners: &[ListenerRecord],
    text: &str,
    now_s: f64,
    ttl_s: f64,
    conversation_s: f64,
    named_only: bool,
    talking_to: Option<(&str, f64)>,
    multi_target: bool,
    ui_selected_ids: &[String],
    anonymous_policy: &str,
    session_id_keys: &[String],
    apply_dedupe: bool,
) -> Value {
    let (alive_raw, _) = compute_active_listeners(listeners, now_s, ttl_s, session_id_keys);
    let (alive, deduped_ids) = if apply_dedupe {
        dedupe_shared_thread_listeners(&alive_raw, session_id_keys)
    } else {
        (alive_raw, Vec::new())
    };

    if alive.is_empty() {
        return json!({
            "ok": true,
            "target_client": Value::Null,
            "addressed": Value::Null,
            "matched_by": Value::Null,
            "ambiguous": Value::Null,
            "targets": [],
            "deduped_clients": deduped_ids,
            "filtered_anonymous": [],
        });
    }

    // Find all explicit name matches
    let mut named_matches: Vec<(usize, isize, usize)> = Vec::new();
    for (idx, l) in alive.iter().enumerate() {
        if let Some(name) = l.effective_name() {
            if let Some(start) = find_name_match(name, text) {
                named_matches.push((start, -(name.chars().count() as isize), idx));
            }
        }
    }

    if !named_matches.is_empty() {
        // Strict `<` preserves Python `min` tie-breaking (first in alive order wins)
        let mut best = named_matches[0];
        for &cand in &named_matches[1..] {
            if (cand.0, cand.1) < (best.0, best.1) {
                best = cand;
            }
        }
        let first_listener = &alive[best.2];
        let first_name = first_listener.effective_name().unwrap_or("");
        let same: Vec<&ListenerRecord> = alive
            .iter()
            .filter(|x| x.effective_name() == Some(first_name))
            .collect();

        if same.len() >= 2 {
            let ask: Vec<String> = same
                .iter()
                .map(|x| format!("{} ({})", first_name, x.kind.as_deref().unwrap_or("agent")))
                .collect();
            return json!({
                "ok": true,
                "target_client": Value::Null,
                "first_client": first_listener.client,
                "first_name": first_name,
                "addressed": Value::Null,
                "matched_by": "ambiguous",
                "ambiguous": ask,
                "targets": [],
                "deduped_clients": deduped_ids,
                "filtered_anonymous": [],
            });
        }

        if multi_target {
            named_matches.sort_by_key(|m| (m.0, m.1));
            let mut seen = HashSet::new();
            let mut targets = Vec::new();
            for &(_, _, idx) in &named_matches {
                let l = &alive[idx];
                if seen.insert(l.client.clone()) {
                    targets.push(json!({
                        "client": l.client,
                        "name": l.effective_name(),
                        "addressed": l.effective_name(),
                        "matched_by": "name",
                    }));
                }
            }
            return json!({
                "ok": true,
                "target_client": first_listener.client,
                "addressed": first_name,
                "matched_by": "name",
                "ambiguous": Value::Null,
                "targets": targets,
                "deduped_clients": deduped_ids,
                "filtered_anonymous": [],
            });
        }

        return json!({
            "ok": true,
            "target_client": first_listener.client,
            "addressed": first_name,
            "matched_by": "name",
            "ambiguous": Value::Null,
            "targets": [{
                "client": first_listener.client,
                "name": first_name,
                "addressed": first_name,
                "matched_by": "name",
            }],
            "deduped_clients": deduped_ids,
            "filtered_anonymous": [],
        });
    }

    if named_only {
        return json!({
            "ok": true,
            "target_client": Value::Null,
            "addressed": Value::Null,
            "matched_by": Value::Null,
            "ambiguous": Value::Null,
            "targets": [],
            "deduped_clients": deduped_ids,
            "filtered_anonymous": [],
        });
    }

    // Apply multi-target UI selection or anonymous MCP fallback policy when multi_target is enabled
    if multi_target {
        if !ui_selected_ids.is_empty() {
            let wanted: HashSet<&str> = ui_selected_ids.iter().map(|s| s.as_str()).collect();
            let selected: Vec<&ListenerRecord> = alive
                .iter()
                .filter(|l| {
                    wanted.contains(l.client.as_str())
                        || wanted.contains(format!("present:{}", l.client).as_str())
                })
                .collect();
            if !selected.is_empty() {
                let targets: Vec<Value> = selected
                    .iter()
                    .map(|l| {
                        json!({
                            "client": l.client,
                            "name": l.effective_name(),
                            "addressed": Value::Null,
                            "matched_by": "ui_selected",
                        })
                    })
                    .collect();
                return json!({
                    "ok": true,
                    "target_client": selected[0].client,
                    "addressed": Value::Null,
                    "matched_by": "ui_selected",
                    "ambiguous": Value::Null,
                    "targets": targets,
                    "deduped_clients": deduped_ids,
                    "filtered_anonymous": [],
                });
            }
        }
        let (filtered, filtered_anon, used_fallback) =
            apply_anonymous_mcp_policy(&alive, anonymous_policy);
        let targets: Vec<Value> = filtered
            .iter()
            .map(|l| {
                json!({
                    "client": l.client,
                    "name": l.effective_name(),
                    "addressed": Value::Null,
                    "matched_by": if used_fallback { "anonymous_fallback" } else { "all_on_call" },
                })
            })
            .collect();
        return json!({
            "ok": true,
            "target_client": filtered.first().map(|l| l.client.as_str()),
            "addressed": Value::Null,
            "matched_by": if used_fallback { "anonymous_fallback" } else { "all_on_call" },
            "ambiguous": Value::Null,
            "targets": targets,
            "deduped_clients": deduped_ids,
            "filtered_anonymous": filtered_anon,
            "used_fallback": used_fallback,
        });
    }

    // Single-target Hearing.addressee path:
    // 1. Conversation stickiness within CONVERSATION_S
    if let Some((cid, spoken_at)) = talking_to {
        if (now_s - spoken_at) <= conversation_s {
            if let Some(cur) = alive.iter().find(|l| l.client == cid) {
                return json!({
                    "ok": true,
                    "target_client": cur.client,
                    "addressed": Value::Null,
                    "matched_by": "conversation",
                    "ambiguous": Value::Null,
                    "targets": [{
                        "client": cur.client,
                        "name": cur.effective_name(),
                        "addressed": Value::Null,
                        "matched_by": "conversation",
                    }],
                    "deduped_clients": deduped_ids,
                    "filtered_anonymous": [],
                });
            }
        }
    }

    // 2. Waiting-first, then most recently active (strict `>` preserves Python `max` tie-break)
    let waiting: Vec<&ListenerRecord> = alive.iter().filter(|l| l.waiting > 0).collect();
    let pool: Vec<&ListenerRecord> = if waiting.is_empty() {
        alive.iter().collect()
    } else {
        waiting
    };
    let mut best = pool[0];
    for &cand in &pool[1..] {
        if cand.active > best.active {
            best = cand;
        }
    }
    let matched_by = if best.waiting > 0 { "waiting" } else { "most_recent" };
    json!({
        "ok": true,
        "target_client": best.client,
        "addressed": Value::Null,
        "matched_by": matched_by,
        "ambiguous": Value::Null,
        "targets": [{
            "client": best.client,
            "name": best.effective_name(),
            "addressed": Value::Null,
            "matched_by": matched_by,
        }],
        "deduped_clients": deduped_ids,
        "filtered_anonymous": [],
    })
}

// ------------------------------------------------------------------ Stateful Roster Store

#[derive(Debug, Default)]
pub struct Roster {
    listeners: Vec<ListenerRecord>,
    index: HashMap<String, usize>,
    next_seq: u64,
    talking_to: Option<(String, f64)>,
}

impl Roster {
    pub fn touch(
        &mut self,
        client: &str,
        kind: Option<&str>,
        name: Option<&str>,
        where_map: Option<BTreeMap<String, String>>,
        now_s: f64,
        present: Option<i64>,
        listens: Option<bool>,
        waiting: Option<i64>,
        can_wake: Option<bool>,
    ) -> Result<ListenerRecord, String> {
        let clen = client.chars().count();
        if clen == 0 || clen > MAX_CLIENT_CHARS {
            return Err("invalid client".to_string());
        }
        let cleaned_kind = clean_name(kind, "kind")?;
        let cleaned_name = clean_name(name, "name")?;

        let idx = if let Some(&i) = self.index.get(client) {
            i
        } else {
            let seq = self.next_seq;
            self.next_seq += 1;
            let rec = ListenerRecord {
                client: client.to_string(),
                kind: None,
                chosen: None,
                given: None,
                active: now_s,
                listens: false,
                waiting: 0,
                where_map: BTreeMap::new(),
                present: 0,
                can_wake: false,
                has_heard: false,
                provider: None,
                ephemeral: false,
                working_on: None,
                seq,
            };
            let i = self.listeners.len();
            self.listeners.push(rec);
            self.index.insert(client.to_string(), i);
            i
        };

        let rec = &mut self.listeners[idx];
        rec.active = now_s;
        if let Some(k) = cleaned_kind {
            rec.kind = Some(k);
        }
        if let Some(n) = cleaned_name {
            rec.chosen = Some(n);
        }
        if let Some(w) = where_map {
            if !w.is_empty() {
                rec.where_map = w;
            }
        }
        if let Some(p) = present {
            rec.present = p;
        }
        if let Some(l) = listens {
            rec.listens = l;
        }
        if let Some(wt) = waiting {
            rec.waiting = wt;
        }
        if let Some(cw) = can_wake {
            rec.can_wake = cw;
        }
        Ok(rec.clone())
    }

    pub fn whoami(&mut self, client: &str, now_s: f64) -> Result<Value, String> {
        self.touch(client, None, None, None, now_s, None, None, None, None)?;
        let agent = compute_agent_of(&self.listeners, client)
            .ok_or_else(|| "unknown agent".to_string())?;
        Ok(json!({
            "id": agent.client,
            "name": agent.effective_name(),
            "given": agent.given,
            "kind": agent.kind,
        }))
    }

    pub fn give_name(
        &mut self,
        client: &str,
        name: Option<&str>,
        now_s: f64,
        ttl_s: f64,
        session_id_keys: &[String],
    ) -> Result<Option<String>, String> {
        let Some(&idx) = self.index.get(client) else {
            return Err("unknown agent".to_string());
        };
        let given = clean_name(name, "name")?;
        if let Some(ref g) = given {
            let g_low = g.to_lowercase();
            let (alive, _) = compute_active_listeners(&self.listeners, now_s, ttl_s, session_id_keys);
            if alive.iter().any(|x| {
                x.client != client
                    && x.effective_name()
                        .map(|n| n.to_lowercase() == g_low)
                        .unwrap_or(false)
            }) {
                return Err(format!("another agent already answers to {g}"));
            }
        }
        self.listeners[idx].given = given.clone();
        Ok(given)
    }

    pub fn sweep(&mut self, now_s: f64, ttl_s: f64) -> Vec<String> {
        let by_client: HashMap<&str, &ListenerRecord> = self
            .listeners
            .iter()
            .map(|l| (l.client.as_str(), l))
            .collect();
        let mut removed = Vec::new();
        let mut keep = Vec::with_capacity(self.listeners.len());
        for l in &self.listeners {
            if !is_present(l, &by_client, now_s, ttl_s) && !l.has_heard {
                removed.push(l.client.clone());
            } else {
                keep.push(l.clone());
            }
        }
        self.listeners = keep;
        self.index.clear();
        for (i, l) in self.listeners.iter().enumerate() {
            self.index.insert(l.client.clone(), i);
        }
        removed
    }
}

#[derive(Debug, Default)]
pub struct RosterStore {
    rosters: HashMap<String, Roster>,
}

fn global_rosters() -> &'static Mutex<RosterStore> {
    static STORE: OnceLock<Mutex<RosterStore>> = OnceLock::new();
    STORE.get_or_init(|| Mutex::new(RosterStore::default()))
}

fn parse_listeners_from_req(req: &Value) -> Option<Vec<ListenerRecord>> {
    let arr = req.get("listeners")?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for (idx, item) in arr.iter().enumerate() {
        let obj = item.as_object()?;
        let client = obj.get("client").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let where_map = obj
            .get("where")
            .or_else(|| obj.get("where_map"))
            .and_then(|v| v.as_object())
            .map(|m| {
                m.iter()
                    .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                    .collect()
            })
            .unwrap_or_default();
        out.push(ListenerRecord {
            client,
            kind: obj.get("kind").and_then(|v| v.as_str()).map(String::from),
            chosen: obj.get("chosen").and_then(|v| v.as_str()).map(String::from),
            given: obj.get("given").and_then(|v| v.as_str()).map(String::from),
            active: obj.get("active").and_then(|v| v.as_f64()).unwrap_or(0.0),
            listens: obj.get("listens").and_then(|v| v.as_bool()).unwrap_or(false),
            waiting: obj.get("waiting").and_then(|v| v.as_i64()).unwrap_or(0),
            where_map,
            present: obj.get("present").and_then(|v| v.as_i64()).unwrap_or(0),
            can_wake: obj.get("can_wake").and_then(|v| v.as_bool()).unwrap_or(false),
            has_heard: obj.get("has_heard").and_then(|v| v.as_bool()).unwrap_or(false),
            provider: obj.get("provider").and_then(|v| v.as_str()).map(String::from),
            ephemeral: obj.get("ephemeral").and_then(|v| v.as_bool()).unwrap_or(false),
            working_on: obj.get("working_on").and_then(|v| v.as_str()).map(String::from),
            seq: idx as u64,
        });
    }
    Some(out)
}

fn parse_string_list(v: Option<&Value>) -> Vec<String> {
    v.and_then(|x| x.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|i| i.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

pub fn handle_hearing_op_in(store: &mut RosterStore, req: &Value) -> Value {
    let Some(op) = req.get("op").and_then(|v| v.as_str()) else {
        return json!({"ok": false, "error": "missing op"});
    };
    let roster_id = req
        .get("roster_id")
        .and_then(|v| v.as_str())
        .unwrap_or("default")
        .to_string();
    let now_s = req.get("now_s").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let ttl_s = req.get("ttl_s").and_then(|v| v.as_f64()).unwrap_or(DEFAULT_TTL_S);
    let conversation_s = req
        .get("conversation_s")
        .and_then(|v| v.as_f64())
        .unwrap_or(DEFAULT_CONVERSATION_S);
    let session_keys = parse_string_list(req.get("session_id_keys"));

    match op {
        "touch" => {
            let client = req.get("client").and_then(|v| v.as_str()).unwrap_or("");
            let kind = req.get("kind").and_then(|v| v.as_str());
            let name = req.get("name").and_then(|v| v.as_str());
            let where_map = req.get("where").and_then(|v| v.as_object()).map(|m| {
                m.iter()
                    .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                    .collect()
            });
            let present = req.get("present").and_then(|v| v.as_i64());
            let listens = req.get("listens").and_then(|v| v.as_bool());
            let waiting = req.get("waiting").and_then(|v| v.as_i64());
            let can_wake = req.get("can_wake").and_then(|v| v.as_bool());
            let roster = store.rosters.entry(roster_id).or_default();
            match roster.touch(client, kind, name, where_map, now_s, present, listens, waiting, can_wake) {
                Ok(rec) => json!({"ok": true, "listener": rec}),
                Err(err) => json!({"ok": false, "error": err}),
            }
        }
        "give_name" => {
            let client = req.get("client").and_then(|v| v.as_str()).unwrap_or("");
            let name = req.get("name").and_then(|v| v.as_str());
            let roster = store.rosters.entry(roster_id).or_default();
            match roster.give_name(client, name, now_s, ttl_s, &session_keys) {
                Ok(given) => json!({"ok": true, "given": given}),
                Err(err) => json!({"ok": false, "error": err}),
            }
        }
        "whoami" => {
            let client = req.get("client").and_then(|v| v.as_str()).unwrap_or("");
            if let Some(listeners) = parse_listeners_from_req(req) {
                if let Some(agent) = compute_agent_of(&listeners, client) {
                    return json!({
                        "ok": true,
                        "whoami": {
                            "id": agent.client,
                            "name": agent.effective_name(),
                            "given": agent.given,
                            "kind": agent.kind,
                        }
                    });
                }
                return json!({"ok": false, "error": "unknown agent"});
            }
            let roster = store.rosters.entry(roster_id).or_default();
            match roster.whoami(client, now_s) {
                Ok(w) => json!({"ok": true, "whoami": w}),
                Err(err) => json!({"ok": false, "error": err}),
            }
        }
        "active_listeners" => {
            let listeners = parse_listeners_from_req(req).unwrap_or_else(|| {
                store
                    .rosters
                    .get(&roster_id)
                    .map(|r| r.listeners.clone())
                    .unwrap_or_default()
            });
            let (alive, agents) = compute_active_listeners(&listeners, now_s, ttl_s, &session_keys);
            let alive_clients: Vec<String> = alive.iter().map(|l| l.client.clone()).collect();
            json!({
                "ok": true,
                "alive_clients": alive_clients,
                "alive": alive,
                "agents": agents,
            })
        }
        "sweep" => {
            if let Some(listeners) = parse_listeners_from_req(req) {
                let by_client: HashMap<&str, &ListenerRecord> =
                    listeners.iter().map(|l| (l.client.as_str(), l)).collect();
                let remove: Vec<String> = listeners
                    .iter()
                    .filter(|l| !is_present(l, &by_client, now_s, ttl_s) && !l.has_heard)
                    .map(|l| l.client.clone())
                    .collect();
                return json!({"ok": true, "remove_clients": remove});
            }
            let roster = store.rosters.entry(roster_id).or_default();
            let removed = roster.sweep(now_s, ttl_s);
            json!({"ok": true, "remove_clients": removed})
        }
        "select_targets_for_utterance" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let named_only = req.get("named_only").and_then(|v| v.as_bool()).unwrap_or(false);
            let multi_target = req.get("multi_target").and_then(|v| v.as_bool()).unwrap_or(false);
            let ui_selected = parse_string_list(req.get("ui_selected_ids"));
            let anon_policy = req
                .get("anonymous_policy")
                .and_then(|v| v.as_str())
                .unwrap_or("fallback_only");
            let apply_dedupe = req
                .get("dedupe_shared_threads")
                .and_then(|v| v.as_bool())
                .unwrap_or(multi_target);

            let talking_to_owned: Option<(String, f64)> = req
                .get("talking_to")
                .and_then(|v| v.as_object())
                .and_then(|m| {
                    let cid = m.get("client")?.as_str()?.to_string();
                    let at = m.get("at")?.as_f64()?;
                    Some((cid, at))
                })
                .or_else(|| store.rosters.get(&roster_id).and_then(|r| r.talking_to.clone()));
            let talking_ref = talking_to_owned.as_ref().map(|(c, t)| (c.as_str(), *t));

            let listeners = parse_listeners_from_req(req).unwrap_or_else(|| {
                store
                    .rosters
                    .get(&roster_id)
                    .map(|r| r.listeners.clone())
                    .unwrap_or_default()
            });
            select_targets_for_utterance(
                &listeners,
                text,
                now_s,
                ttl_s,
                conversation_s,
                named_only,
                talking_ref,
                multi_target,
                &ui_selected,
                anon_policy,
                &session_keys,
                apply_dedupe,
            )
        }
        "dedupe_shared_thread_listeners" => {
            let listeners = parse_listeners_from_req(req).unwrap_or_else(|| {
                store
                    .rosters
                    .get(&roster_id)
                    .map(|r| r.listeners.clone())
                    .unwrap_or_default()
            });
            let (kept, dropped) = dedupe_shared_thread_listeners(&listeners, &session_keys);
            let kept_clients: Vec<String> = kept.iter().map(|l| l.client.clone()).collect();
            json!({
                "ok": true,
                "kept_clients": kept_clients,
                "dropped_clients": dropped,
                "listeners": kept,
            })
        }
        "anonymous_mcp_fallback_policy" => {
            let policy = req
                .get("policy")
                .and_then(|v| v.as_str())
                .unwrap_or("fallback_only");
            let listeners = parse_listeners_from_req(req).unwrap_or_else(|| {
                store
                    .rosters
                    .get(&roster_id)
                    .map(|r| r.listeners.clone())
                    .unwrap_or_default()
            });
            let (kept, dropped, used_fallback) = apply_anonymous_mcp_policy(&listeners, policy);
            let kept_clients: Vec<String> = kept.iter().map(|l| l.client.clone()).collect();
            json!({
                "ok": true,
                "kept_clients": kept_clients,
                "filtered_anonymous": dropped,
                "used_fallback": used_fallback,
                "listeners": kept,
            })
        }
        "seat_key" => {
            let listeners = parse_listeners_from_req(req).unwrap_or_default();
            if let Some(first) = listeners.first() {
                json!({"ok": true, "seat_key": seat_key(first, &session_keys)})
            } else {
                json!({"ok": false, "error": "missing listener"})
            }
        }
        "reset" => {
            store.rosters.remove(&roster_id);
            json!({"ok": true})
        }
        other => json!({"ok": false, "error": format!("unknown hearing op: {other}")}),
    }
}

pub fn handle_hearing_op(req: &Value) -> Value {
    let mut store = global_rosters().lock().unwrap_or_else(|e| e.into_inner());
    handle_hearing_op_in(&mut store, req)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_listener(client: &str, name: Option<&str>, active: f64, listens: bool, waiting: i64, present: i64) -> ListenerRecord {
        ListenerRecord {
            client: client.to_string(),
            kind: Some("agent-cli".to_string()),
            chosen: name.map(String::from),
            given: None,
            active,
            listens,
            waiting,
            where_map: BTreeMap::new(),
            present,
            can_wake: false,
            has_heard: false,
            provider: None,
            ephemeral: false,
            working_on: None,
            seq: 0,
        }
    }

    #[test]
    fn name_matching_handles_hyphens_spaces_and_word_boundaries() {
        assert_eq!(find_name_match("voice-team", "Hey Voice Team check this"), Some(4));
        assert_eq!(find_name_match("voice-team", "voiceteam, run tests"), Some(0));
        assert_eq!(find_name_match("voice-team", "myvoiceteam should not match"), None);
        assert_eq!(find_name_match("voice-team", "voiceteams should not match"), None);
    }

    #[test]
    fn dedupe_shared_thread_keeps_named_over_anonymous_mcp() {
        let mut anon = mk_listener("mcp_a132cb78fcb742afb47ae942f047d706", None, 100.0, true, 0, 1);
        anon.where_map.insert("T3CODE_THREAD_ID".into(), "shared-thread-1".into());
        let mut named = mk_listener("t3-worker-1", Some("WorkerAlpha"), 99.0, true, 0, 1);
        named.where_map.insert("T3CODE_THREAD_ID".into(), "shared-thread-1".into());

        let (kept, dropped) = dedupe_shared_thread_listeners(&[anon, named], &[]);
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].client, "t3-worker-1");
        assert_eq!(dropped, vec!["mcp_a132cb78fcb742afb47ae942f047d706"]);
    }

    #[test]
    fn anonymous_mcp_fallback_policy_excludes_passive_when_named_exists_and_keeps_when_alone() {
        let anon = mk_listener("mcp_21f46cfc5ea44722bbd3f397921c444e", None, 100.0, false, 0, 1);
        let named = mk_listener("mcp_b16be749b26f4146bb857161281bdc47#alpha", Some("Alpha"), 100.0, true, 0, 1);

        let (kept1, dropped1, fb1) = apply_anonymous_mcp_policy(&[anon.clone(), named], "fallback_only");
        assert_eq!(kept1.len(), 1);
        assert_eq!(kept1[0].effective_name(), Some("Alpha"));
        assert_eq!(dropped1, vec!["mcp_21f46cfc5ea44722bbd3f397921c444e"]);
        assert!(!fb1);

        let (kept2, dropped2, fb2) = apply_anonymous_mcp_policy(&[anon], "fallback_only");
        assert_eq!(kept2.len(), 1);
        assert!(dropped2.is_empty());
        assert!(fb2);
    }

    #[test]
    fn stateful_roster_touch_whoami_and_target_selection() {
        let mut store = RosterStore::default();
        let r1 = handle_hearing_op_in(
            &mut store,
            &json!({
                "op": "touch",
                "roster_id": "test-1",
                "client": "conn1",
                "kind": "cli",
                "now_s": 10.0,
                "present": 1
            }),
        );
        assert_eq!(r1["ok"], true);
        let r2 = handle_hearing_op_in(
            &mut store,
            &json!({
                "op": "touch",
                "roster_id": "test-1",
                "client": "conn1#builder",
                "kind": "cli",
                "name": "Builder",
                "now_s": 11.0,
                "listens": true,
                "waiting": 1
            }),
        );
        assert_eq!(r2["ok"], true);

        let who = handle_hearing_op_in(
            &mut store,
            &json!({"op": "whoami", "roster_id": "test-1", "client": "conn1", "now_s": 12.0}),
        );
        assert_eq!(who["whoami"]["id"], "conn1#builder");
        assert_eq!(who["whoami"]["name"], "Builder");

        let sel = handle_hearing_op_in(
            &mut store,
            &json!({
                "op": "select_targets_for_utterance",
                "roster_id": "test-1",
                "text": "Builder, run the build",
                "now_s": 13.0
            }),
        );
        assert_eq!(sel["target_client"], "conn1#builder");
        assert_eq!(sel["addressed"], "Builder");
        assert_eq!(sel["matched_by"], "name");
    }

    #[test]
    fn ambiguity_detection_reports_duplicate_names() {
        let a = mk_listener("c1#duo", Some("Duo"), 10.0, true, 1, 1);
        let b = mk_listener("c2#duo", Some("Duo"), 11.0, true, 1, 1);
        let res = select_targets_for_utterance(
            &[a, b],
            "Duo, check status",
            12.0,
            600.0,
            180.0,
            false,
            None,
            false,
            &[],
            "fallback_only",
            &[],
            false,
        );
        assert_eq!(res["matched_by"], "ambiguous");
        assert_eq!(res["ambiguous"].as_array().unwrap().len(), 2);
    }
}
