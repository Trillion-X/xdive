//! XSS-escaped HTML renderer for the live-edit room page (`room_page.py` parity).

use crate::error::RoomError;
use crate::room_ask::format_clock;
use crate::room_comments::read_comments;
use chrono::Local;
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::DirBuilderExt;

pub const LIVE_COMMENTS: usize = 5;

pub const STYLE: &str = r#"
:root { color-scheme: light dark; --ink: #1d1d1f; --muted: #6e6e73; --line: #d2d2d7; --bg: #fbfbfd; --accent: #0a64d8; }
@media (prefers-color-scheme: dark) { :root { --ink: #f5f5f7; --muted: #a1a1a6; --line: #3a3a3c; --bg: #1c1c1e; --accent: #4da3ff; } }
body { margin: 0; font: 15px/1.45 -apple-system, system-ui, sans-serif; color: var(--ink); background: var(--bg); }
main { max-width: 960px; margin: 0 auto; padding: 24px 16px; }
h1 { font-size: 20px; margin: 0 0 16px; }
h2 { font-size: 16px; margin: 20px 0 8px; }
nav { display: flex; gap: 8px; border-bottom: 1px solid var(--line); margin-bottom: 16px; }
nav button { font: inherit; background: none; border: 0; padding: 8px 12px; color: var(--muted); cursor: pointer; border-bottom: 2px solid transparent; }
nav button[aria-selected="true"] { color: var(--ink); border-bottom-color: var(--accent); }
section[hidden] { display: none; }
table { width: 100%; border-collapse: collapse; font-size: 13px; }
th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; word-break: break-word; }
.refused { color: #c0392b; }
.card { border: 1px solid var(--line); border-radius: 10px; padding: 12px 14px; margin-bottom: 12px; }
.comment { border-left: 3px solid var(--accent); padding: 4px 10px; margin: 8px 0; }
form textarea { width: 100%; min-height: 72px; font: inherit; box-sizing: border-box; padding: 8px; color: var(--ink); background: var(--bg); border: 1px solid var(--line); border-radius: 8px; }
form button { margin-top: 8px; font: inherit; padding: 8px 14px; border-radius: 8px; border: 0; background: var(--accent); color: #fff; cursor: pointer; }
"#;

pub const SCRIPT: &str = r#"
document.querySelectorAll('nav button').forEach(function (b) {
  b.addEventListener('click', function () {
    document.querySelectorAll('nav button').forEach(function (o) { o.setAttribute('aria-selected', o === b ? 'true' : 'false'); });
    document.querySelectorAll('section[data-tab]').forEach(function (s) { s.hidden = s.dataset.tab !== b.dataset.tab; });
  });
});
"#;

/// Strict HTML/XSS escaping matching Python `html.escape(value, quote=True)`.
pub fn escape_html(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#x27;"),
            other => out.push(other),
        }
    }
    out
}

fn esc_val(val: Option<&Value>) -> String {
    match val {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => escape_html(s),
        Some(other) => escape_html(&other.to_string()),
    }
}

fn format_point(val: Option<&Value>) -> String {
    let Some(arr) = val.and_then(Value::as_array) else {
        return String::new();
    };
    if arr.len() < 2 {
        return String::new();
    }
    match (arr[0].as_f64(), arr[1].as_f64()) {
        (Some(x), Some(y)) if x.is_finite() && y.is_finite() => format!("{x}, {y}"),
        _ => String::new(),
    }
}

fn step_card(row: Option<&Value>) -> String {
    let Some(r) = row else {
        return r#"<div class="card">No step has run yet today.</div>"#.to_string();
    };
    let pt = format_point(r.get("point"));
    let point_label = if pt.is_empty() {
        "no point (typing)"
    } else {
        pt.as_str()
    };
    let outcome = r.get("outcome").and_then(Value::as_str).unwrap_or("");
    let refused = if outcome == "refused" {
        format!(r#"<p class="refused">Refused: {}</p>"#, esc_val(r.get("error")))
    } else {
        String::new()
    };
    let reason = match r.get("reason").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        Some(rsn) => format!("<p>Reason: {}</p>", escape_html(rsn)),
        None => "<p>Reason: none was written with this step.</p>".to_string(),
    };
    let at_str = r.get("at").and_then(Value::as_str).unwrap_or("");
    format!(
        r#"<div class="card"><strong>{}</strong><p>{} at {}, point {}, outcome {}</p>{}{}</div>"#,
        esc_val(r.get("step")),
        esc_val(r.get("agent")),
        escape_html(&format_clock(at_str)),
        escape_html(point_label),
        escape_html(outcome),
        reason,
        refused
    )
}

fn render_comments_html(rows: &[Value]) -> String {
    if rows.is_empty() {
        return "<p>No comments today.</p>".to_string();
    }
    let mut out = String::new();
    for row in rows {
        let at_str = row.get("at").and_then(Value::as_str).unwrap_or("");
        out.push_str(&format!(
            r#"<div class="comment"><p>{}</p><small>{}</small></div>"#,
            esc_val(row.get("text")),
            escape_html(&format_clock(at_str))
        ));
    }
    out
}

fn history_table(rows: &[Value]) -> String {
    if rows.is_empty() {
        return "<p>No steps today.</p>".to_string();
    }
    let mut body = String::new();
    for row in rows.iter().rev() {
        let outcome = row.get("outcome").and_then(Value::as_str).unwrap_or("");
        let cls = if outcome == "refused" {
            r#" class="refused""#
        } else {
            ""
        };
        let at_str = row.get("at").and_then(Value::as_str).unwrap_or("");
        body.push_str(&format!(
            "<tr><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td{cls}>{}</td><td>{}</td></tr>",
            escape_html(&format_clock(at_str)),
            esc_val(row.get("agent")),
            esc_val(row.get("step")),
            escape_html(&format_point(row.get("point"))),
            esc_val(row.get("reason")),
            escape_html(outcome),
            esc_val(row.get("error")),
        ));
    }
    format!(
        "<table><thead><tr><th>Time</th><th>AI</th><th>Step</th><th>Point</th><th>Reason</th><th>Outcome</th><th>Refusal</th></tr></thead><tbody>{body}</tbody></table>"
    )
}

fn comment_box(token: Option<&str>, serve_hint: &str) -> String {
    match token {
        None => format!(
            "<p>Start the room ({}) to leave a comment here.</p>",
            escape_html(serve_hint)
        ),
        Some(tok) => format!(
            r#"<form method="post" action="/comment"><input type="hidden" name="token" value="{}"><label for="comment-text">Comment on the live edit</label><textarea id="comment-text" name="text" required maxlength="2000"></textarea><button type="submit">Keep comment</button></form>"#,
            escape_html(tok)
        ),
    }
}

/// Build the full XSS-safe live-edit room HTML document with Live and History tabs.
pub fn build_room_page(
    data_dir: Option<&Path>,
    token: Option<&str>,
    steps: &[Value],
    comments: Option<&[Value]>,
    serve_hint: &str,
) -> Result<String, RoomError> {
    let loaded_comments: Vec<Value>;
    let comment_rows: &[Value] = match comments {
        Some(c) => c,
        None => {
            loaded_comments = match data_dir {
                Some(d) => read_comments(d, None)?,
                None => Vec::new(),
            };
            &loaded_comments
        }
    };
    let live_slice = if comment_rows.len() > LIVE_COMMENTS {
        &comment_rows[comment_rows.len() - LIVE_COMMENTS..]
    } else {
        comment_rows
    };
    let day = Local::now().format("%A %d %B %Y").to_string();
    Ok(format!(
        r#"<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Live edit room</title><style>{STYLE}</style></head>
<body><main>
<h1>Live edit room, {}</h1>
<nav role="tablist">
<button role="tab" type="button" data-tab="live" aria-selected="true" aria-controls="live">Live</button>
<button role="tab" type="button" data-tab="history" aria-selected="false" aria-controls="history">History</button>
</nav>
<section id="live" data-tab="live" role="tabpanel">
<h2>Newest step</h2>
{}
<h2>Newest comments</h2>
{}
<h2>Your comment</h2>
{}
</section>
<section id="history" data-tab="history" role="tabpanel" hidden>
<h2>Every step today ({})</h2>
{}
<h2>Every comment today ({})</h2>
{}
</section>
</main><script>{SCRIPT}</script></body></html>
"#,
        escape_html(&day),
        step_card(steps.last()),
        render_comments_html(live_slice),
        comment_box(token, serve_hint),
        steps.len(),
        history_table(steps),
        comment_rows.len(),
        render_comments_html(comment_rows),
    ))
}

/// Write the static page (without comment form) to `data_dir/room/index.html` and return its path.
pub fn render_room_page(
    data_dir: &Path,
    steps: &[Value],
    serve_hint: &str,
) -> Result<PathBuf, RoomError> {
    let folder = data_dir.join("room");
    if !folder.exists() {
        #[cfg(unix)]
        {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&folder)?;
        }
        #[cfg(not(unix))]
        {
            fs::create_dir_all(&folder)?;
        }
    }
    let target = folder.join("index.html");
    let html_doc = build_room_page(Some(data_dir), None, steps, None, serve_hint)?;
    fs::write(&target, html_doc)?;
    Ok(target)
}
