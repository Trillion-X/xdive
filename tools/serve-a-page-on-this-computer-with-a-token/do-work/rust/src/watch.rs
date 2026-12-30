//! Static HTML watch page & live job JSON event stream payloads (`watch_page.py` + `watch_server.py` parity).

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use std::sync::{OnceLock, RwLock};

pub const WATCH_PAGE_HTML: &str = r#"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Live watch</title>
<style>
:root { color-scheme: light dark; --bg: #f6f6f4; --fg: #1d1d1b; --muted: #6b6b66; --line: #d9d9d4; --bad: #b42318; --ok: #1f7a3a; }
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) { --bg: #161615; --fg: #ecece8; --muted: #9b9b94; --line: #33332f; --bad: #ff8a80; --ok: #7fd29a; } }
:root[data-theme="dark"] { --bg: #161615; --fg: #ecece8; --muted: #9b9b94; --line: #33332f; --bad: #ff8a80; --ok: #7fd29a; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.5 -apple-system, system-ui, sans-serif; }
main { max-width: 760px; margin: 0 auto; padding: 24px 16px 48px; }
h1 { font-size: 22px; margin: 0 0 4px; text-wrap: balance; }
h2 { font-size: 15px; margin: 28px 0 8px; color: var(--muted); font-weight: 600; }
.now { font-size: 18px; margin: 8px 0 0; text-wrap: pretty; }
.meta { color: var(--muted); font-size: 14px; }
ol, ul { list-style: none; margin: 0; padding: 0; }
li { border-top: 1px solid var(--line); padding: 8px 0; display: grid; grid-template-columns: 96px 1fr; gap: 12px; }
li .when { color: var(--muted); font-variant-numeric: tabular-nums; font-size: 14px; }
li.failed .text { color: var(--bad); }
li.check .text { color: var(--ok); }
.empty { color: var(--muted); }
</style>
</head>
<body>
<main data-screen="app">
  <h1 id="title">Live watch</h1>
  <p class="now" id="now"></p>
  <p class="meta" id="state"></p>
  <h2>Steps and checks</h2>
  <ol id="steps"></ol>
  <h2>Words heard</h2>
  <ul id="words"></ul>
</main>
<script>
(function () {
  var job = decodeURIComponent(location.pathname.split("/").pop());
  var after = 0, events = [], words = [];
  var titleEl = document.getElementById("title"), nowEl = document.getElementById("now"),
      stateEl = document.getElementById("state"), stepsEl = document.getElementById("steps"),
      wordsEl = document.getElementById("words");
  var fmt = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", second: "2-digit", timeZoneName: "short" });
  function row(list, cls, when, text) {
    var li = document.createElement("li");
    if (cls) li.className = cls;
    var w = document.createElement("span"); w.className = "when"; w.textContent = when;
    var t = document.createElement("span"); t.className = "text"; t.textContent = text;
    li.appendChild(w); li.appendChild(t); list.appendChild(li);
  }
  function render() {
    stepsEl.textContent = ""; wordsEl.textContent = "";
    var last = null;
    events.forEach(function (e) {
      var cls = e.kind === "failed" ? "failed" : (e.kind === "check" ? "check" : "");
      row(stepsEl, cls, fmt.format(new Date(e.ts * 1000)), e.text);
      if (e.kind !== "silence") last = e;
    });
    if (!events.length) { var p = document.createElement("li"); p.className = "empty"; p.textContent = "No events yet."; stepsEl.appendChild(p); }
    words.forEach(function (w) { row(wordsEl, "", fmt.format(new Date(w.ts * 1000)), w.text); });
    if (!words.length) { var q = document.createElement("li"); q.className = "empty"; q.textContent = "No words heard yet."; wordsEl.appendChild(q); }
    nowEl.textContent = last ? "Now: " + last.text : "Waiting for the first event.";
  }
  function poll() {
    fetch("/watch/" + encodeURIComponent(job) + ".json?after=" + after, { cache: "no-store" })
      .then(function (r) { if (!r.ok) throw new Error(r.status); return r.json(); })
      .then(function (d) {
        titleEl.textContent = d.title || "Live watch";
        events = events.concat(d.events); words = words.concat(d.words);
        after = d.last_seq;
        var parts = [d.state === "finished" ? "Job finished" : "Job running"];
        parts.push(d.progress ? "progress speech on" : "progress speech off");
        stateEl.textContent = parts.join(" · ");
        render();
        setTimeout(poll, 1000);
      })
      .catch(function () { stateEl.textContent = "No live link to this job right now. Retrying."; setTimeout(poll, 2000); });
  }
  poll();
})();
</script>
</body>
</html>
"#;

fn job_id_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[A-Za-z0-9_.-]{1,64}$").unwrap())
}

/// Pattern 12: Strict allowlist for job IDs (blocks path traversal & control chars).
pub fn is_valid_job_id(job: &str) -> bool {
    !job.is_empty() && !job.contains("..") && job_id_regex().is_match(job)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchEvent {
    pub seq: i64,
    pub ts: f64,
    #[serde(default)]
    pub job: String,
    pub kind: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ok: Option<bool>,
}

impl WatchEvent {
    pub fn to_public_json(&self) -> Value {
        let mut obj = json!({
            "seq": self.seq,
            "ts": self.ts,
            "kind": self.kind,
            "text": self.text,
        });
        if let Some(ok_val) = self.ok {
            if let Some(m) = obj.as_object_mut() {
                m.insert("ok".to_string(), json!(ok_val));
            }
        }
        obj
    }
}

pub trait WatchStore: Send + Sync {
    fn read(&self, job: &str, after: i64) -> Vec<WatchEvent>;
    fn words_since(&self, seq: i64) -> Vec<WatchEvent>;
    fn last_seq(&self) -> i64;
}

/// Thread-safe in-memory watch event store for standalone & embedded service use.
#[derive(Debug, Default)]
pub struct InMemoryWatchStore {
    events: RwLock<Vec<WatchEvent>>,
    words: RwLock<Vec<WatchEvent>>,
}

impl InMemoryWatchStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push_event(&self, event: WatchEvent) {
        if let Ok(mut guard) = self.events.write() {
            guard.push(event);
        }
    }

    pub fn push_word(&self, word: WatchEvent) {
        if let Ok(mut guard) = self.words.write() {
            guard.push(word);
        }
    }
}

impl WatchStore for InMemoryWatchStore {
    fn read(&self, job: &str, after: i64) -> Vec<WatchEvent> {
        let Ok(guard) = self.events.read() else {
            return Vec::new();
        };
        guard
            .iter()
            .filter(|e| e.job == job && e.seq > after)
            .cloned()
            .collect()
    }

    fn words_since(&self, seq: i64) -> Vec<WatchEvent> {
        let Ok(guard) = self.words.read() else {
            return Vec::new();
        };
        guard.iter().filter(|w| w.seq > seq).cloned().collect()
    }

    fn last_seq(&self) -> i64 {
        let max_e = self
            .events
            .read()
            .ok()
            .and_then(|g| g.iter().map(|e| e.seq).max())
            .unwrap_or(0);
        let max_w = self
            .words
            .read()
            .ok()
            .and_then(|g| g.iter().map(|w| w.seq).max())
            .unwrap_or(0);
        max_e.max(max_w)
    }
}

/// Read `data_dir/watch/progress.json` (defaults to `true` when absent).
pub fn default_progress_on(data_dir: &Path) -> bool {
    let row = data_dir.join("watch").join("progress.json");
    if !row.is_file() {
        return true;
    }
    fs::read_to_string(&row)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .and_then(|v| v.get("progress").and_then(Value::as_bool))
        .unwrap_or(true)
}

/// Build the `/watch/<job>.json?after=<seq>` JSON payload (returns `None` when job has no events).
pub fn build_job_payload<F>(
    store: &dyn WatchStore,
    data_dir: &Path,
    job: &str,
    after: i64,
    is_progress_on: F,
) -> Option<Value>
where
    F: Fn(&Path) -> bool,
{
    let all_events = store.read(job, 0);
    if all_events.is_empty() {
        return None;
    }
    let started = all_events[0].seq;
    let title_event = all_events
        .iter()
        .find(|e| e.kind == "started")
        .unwrap_or(&all_events[0]);
    let state = if all_events
        .last()
        .is_some_and(|e| e.kind == "finished")
    {
        "finished"
    } else {
        "running"
    };
    let since_seq = after.max(started - 1);
    let words = store.words_since(since_seq);
    let delta_events = store.read(job, after.max(0));
    Some(json!({
        "job": job,
        "title": title_event.text,
        "state": state,
        "progress": is_progress_on(data_dir),
        "events": delta_events.iter().map(WatchEvent::to_public_json).collect::<Vec<_>>(),
        "words": words.iter().map(WatchEvent::to_public_json).collect::<Vec<_>>(),
        "last_seq": store.last_seq(),
    }))
}
