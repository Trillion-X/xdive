//! CLI entry point for `read-what-is-on-screen` supporting:
//! - `notes --json list`
//! - `notes --json add -- <app> <note>`
//! - `notes --json remove -- <app>`
//! - `notes --json clear`
//! - `elements-op` (reads JSON op from stdin)

use read_what_is_on_screen::app_notes::AppNotesStore;
use read_what_is_on_screen::{handle_app_notes_op_json, handle_elements_op_json};
use std::io::Read;
use std::path::PathBuf;

fn default_data_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("XDIVE_DATA_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".config").join("xdive")
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        let mut buf = String::new();
        let _ = std::io::stdin().read_to_string(&mut buf);
        println!("{}", handle_elements_op_json(&buf));
        return;
    }

    if args[0] == "notes" {
        let mut data_dir = default_data_dir();
        let mut positional = Vec::new();
        let mut after_dd = false;
        let mut i = 1;
        while i < args.len() {
            let a = &args[i];
            if !after_dd && a == "--" {
                after_dd = true;
            } else if !after_dd && a == "--json" {
                // always JSON
            } else if !after_dd && a == "--data-dir" && i + 1 < args.len() {
                data_dir = PathBuf::from(&args[i + 1]);
                i += 1;
            } else {
                positional.push(a.clone());
            }
            i += 1;
        }
        let op = positional.first().map(|s| s.as_str()).unwrap_or("list");
        let app = positional.get(1).map(|s| s.as_str());
        let note = positional.get(2).map(|s| s.as_str());
        let store = AppNotesStore::in_data_dir(&data_dir);
        let ans = store.run_answer_op(op, app, note, true);
        println!(
            "{}",
            serde_json::to_string(&ans).unwrap_or_else(|_| "{\"ok\":false}".to_string())
        );
        return;
    }

    if args[0] == "notes-op" {
        let mut buf = String::new();
        let _ = std::io::stdin().read_to_string(&mut buf);
        println!("{}", handle_app_notes_op_json(&buf));
        return;
    }

    let mut buf = String::new();
    let _ = std::io::stdin().read_to_string(&mut buf);
    println!("{}", handle_elements_op_json(&buf));
}
