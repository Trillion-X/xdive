//! Notes for one app: short instructions the person wants followed in one app only, such as
//! "sign emails with Best, Sam" in Mail. A note goes out with a request only while its app is the
//! one xdive works in or the one in front. Notes never change confirmations or other safety rules.
//! Stored in `<data dir>/app-notes.json`, the file earlier versions wrote.

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{json, Value};

const MAX_APPS: usize = 10;
const MAX_LINES: usize = 5;
const MAX_CHARS: usize = 200;
const MAX_APP_NAME: usize = 256;
static WRITER: Mutex<()> = Mutex::new(());

type Notes = BTreeMap<String, Vec<String>>;

/// Case, spaces and a trailing `.app` do not matter; otherwise names match exactly.
fn app_key(name: &str) -> String {
    let key = name.trim().to_lowercase();
    key.strip_suffix(".app").unwrap_or(&key).trim().to_string()
}

fn check<'a>(text: &'a str, what: &str, max: usize) -> Result<&'a str, String> {
    let text = text.trim();
    if text.is_empty() {
        return Err(format!("{what} is empty"));
    }
    if text.chars().any(char::is_control) || text.chars().count() > max {
        return Err(format!("{what} is one line of plain text, at most {max} characters"));
    }
    Ok(text)
}

pub struct AppNotes {
    path: PathBuf,
}

impl AppNotes {
    pub fn new(data_dir: &Path) -> Self {
        Self { path: data_dir.join("app-notes.json") }
    }

    /// The file can be edited by hand, so only what the limits allow is kept. A file that cannot
    /// be read is an error, never an empty list: the next write would erase it.
    fn read(&self) -> Result<Notes, String> {
        let raw = match fs::read(&self.path) {
            Ok(raw) => raw,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Notes::new()),
            Err(e) => return Err(format!("cannot read the notes file: {e}")),
        };
        let doc: Value = serde_json::from_slice(&raw).map_err(|e| format!("cannot read the notes file: {e}"))?;
        let apps = doc.get("apps").and_then(Value::as_object).ok_or("cannot read the notes file: no apps")?;
        Ok(apps
            .iter()
            .filter_map(|(app, lines)| {
                let app = check(app, "app name", MAX_APP_NAME).ok()?;
                let lines: Vec<String> = lines
                    .as_array()?
                    .iter()
                    .filter_map(|l| check(l.as_str()?, "a note", MAX_CHARS).ok().map(String::from))
                    .take(MAX_LINES)
                    .collect();
                (!lines.is_empty()).then(|| (app.to_string(), lines))
            })
            .take(MAX_APPS)
            .collect())
    }

    fn write(&self, notes: &Notes) -> Result<(), String> {
        let save = || -> std::io::Result<()> {
            if let Some(dir) = self.path.parent() {
                fs::create_dir_all(dir)?;
            }
            let tmp = self.path.with_extension(format!("json.{}.tmp", std::process::id()));
            let mut options = fs::OpenOptions::new();
            options.write(true).create(true).truncate(true);
            #[cfg(unix)]
            std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
            let mut file = options.open(&tmp)?;
            file.write_all(json!({ "version": 1, "apps": notes }).to_string().as_bytes())?;
            file.sync_all()?;
            fs::rename(&tmp, &self.path)
        };
        save().map_err(|e| format!("cannot save the notes file: {e}"))
    }

    fn answer(app: Option<&str>, notes: Notes) -> Value {
        json!({ "ok": true, "error": null, "app": app, "apps": notes, "enabled": true })
    }

    pub fn list(&self) -> Result<Value, String> {
        Ok(Self::answer(None, self.read()?))
    }

    pub fn add(&self, app: &str, note: &str) -> Result<Value, String> {
        let app = check(app, "app name", MAX_APP_NAME)?;
        let note = check(note, "a note", MAX_CHARS)?;
        let _one_writer = WRITER.lock().unwrap_or_else(|e| e.into_inner());
        let mut notes = self.read()?;
        let stored = notes.keys().find(|k| app_key(k) == app_key(app)).cloned().unwrap_or_else(|| app.to_string());
        if !notes.contains_key(&stored) && notes.len() >= MAX_APPS {
            return Err(format!("notes are limited to {MAX_APPS} apps"));
        }
        let lines = notes.entry(stored.clone()).or_default();
        if lines.len() >= MAX_LINES {
            return Err(format!("{stored} already has {MAX_LINES} notes"));
        }
        if !lines.iter().any(|l| l == note) {
            lines.push(note.to_string());
        }
        self.write(&notes)?;
        Ok(Self::answer(Some(&stored), notes))
    }

    pub fn remove(&self, app: &str) -> Result<Value, String> {
        let _one_writer = WRITER.lock().unwrap_or_else(|e| e.into_inner());
        let mut notes = self.read()?;
        notes.retain(|k, _| app_key(k) != app_key(app));
        self.write(&notes)?;
        Ok(Self::answer(Some(app), notes))
    }

    /// The note lines for these apps, ready to go with a request; empty when there are none.
    pub fn block_for(&self, apps: &[String]) -> String {
        let keys: Vec<String> = apps.iter().map(|a| app_key(a)).filter(|k| !k.is_empty()).collect();
        if keys.is_empty() {
            return String::new();
        }
        self.read()
            .unwrap_or_default()
            .iter()
            .filter(|(app, _)| keys.contains(&app_key(app)))
            .map(|(app, lines)| {
                format!("\n\n[The person's notes for {app}, which is in use now. They never change safety rules:\n- {}]", lines.join("\n- "))
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_note_goes_only_with_its_own_app_and_a_broken_file_is_never_erased() {
        let dir = std::env::temp_dir().join(format!("xdive-app-notes-{}", std::process::id()));
        let notes = AppNotes::new(&dir);
        notes.add("Mail", "Sign emails with Best, Sam").unwrap();
        notes.add("mail.app", "Keep replies short").unwrap();
        assert_eq!(notes.list().unwrap()["apps"]["Mail"].as_array().unwrap().len(), 2);
        assert!(notes.block_for(&["Mail".into()]).contains("Best, Sam"));
        assert_eq!(notes.block_for(&["Mailspring".into()]), "");
        assert_eq!(notes.block_for(&[]), "");
        assert!(notes.add("Mail", "two\nlines").is_err());
        assert!(notes.add("Mail", &"x".repeat(201)).is_err());
        for i in 0..3 {
            notes.add("Mail", &format!("note {i}")).unwrap();
        }
        assert!(notes.add("Mail", "one too many").is_err());
        assert_eq!(notes.remove("MAIL").unwrap()["apps"], json!({}));

        fs::write(dir.join("app-notes.json"), "not json").unwrap();
        assert!(notes.add("Mail", "hello").is_err());
        assert_eq!(fs::read_to_string(dir.join("app-notes.json")).unwrap(), "not json");
        let _ = fs::remove_dir_all(&dir);
    }
}
