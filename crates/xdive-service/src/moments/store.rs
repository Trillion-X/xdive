//! What a person has of their own, in `moments.sqlite`: rows, switches, filled-in blanks, kept numbers and what stays.
//! What ships is read from the packs and never copied in here, so an update can't take anything away.

use crate::memory_store::SqliteConn;
use play_moments::keeper::{self, Kept, Mine, STEPS_BACK};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::path::Path;

pub const FILE: &str = "moments.sqlite";
const SHAPE: i64 = 1;

const TABLES: &str = "
CREATE TABLE IF NOT EXISTS mine (id TEXT PRIMARY KEY, held TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS before (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, held TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS before_id ON before (id, seq);
CREATE TABLE IF NOT EXISTS boxes (row TEXT NOT NULL, name TEXT NOT NULL, who TEXT NOT NULL, number TEXT NOT NULL, PRIMARY KEY (row, name, who));
CREATE TABLE IF NOT EXISTS staying (run_key TEXT PRIMARY KEY, held TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS kept (name TEXT PRIMARY KEY, held TEXT NOT NULL);";

pub struct Store {
    conn: SqliteConn,
    /// Why nothing is kept, in words for the person.
    problem: Option<String>,
}

fn read(text: &str) -> Option<Mine> {
    Mine::read(&serde_json::from_str(text).ok()?)
}

impl Store {
    /// Opening the menu once may have left an empty store. Only active rows need the clock at launch.
    pub fn has_work(folder: &Path) -> bool {
        let path = folder.join(FILE);
        if !path.exists() { return false; }
        let Ok(conn) = SqliteConn::open(Some(&path)) else { return true };
        conn.query_i64("SELECT EXISTS(SELECT 1 FROM staying) OR EXISTS(SELECT 1 FROM mine WHERE
            NOT json_extract(held, '$.forgotten') AND COALESCE(json_extract(held, '$.on'),
                json_extract(held, '$.row') IS NOT NULL AND json_extract(held, '$.maker') = ''))").unwrap_or(1) != 0
    }

    /// A file from a newer xDive is left alone, and a broken one is put aside under another name. Neither is written over.
    pub fn open(folder: &Path) -> Store {
        let path = folder.join(FILE);
        let _ = std::fs::create_dir_all(folder);
        let problem = match Self::open_file(&path) {
            Ok(conn) => return Store { conn, problem: None },
            Err(Trouble::Newer) => "Your moments were saved by a newer xDive. Update xDive to see them. Until then, nothing new is kept.".to_string(),
            Err(Trouble::Busy(why)) => {
                eprintln!("xdive-service: {FILE} can't be opened: {why}");
                "Your moments can't be opened right now. Until xDive starts again, nothing new is kept.".to_string()
            }
            Err(Trouble::Broken) => {
                let aside = folder.join(format!("moments-unreadable-{}.sqlite", crate::state::now_unix_ms()));
                let moved = std::fs::rename(&path, &aside);
                for side in ["-wal", "-shm"] {
                    let _ = std::fs::rename(folder.join(format!("{FILE}{side}")), format!("{}{side}", aside.display()));
                }
                let words = format!("Your moments could not be read. They are kept in {}, and you start with none.", aside.display());
                if let (Ok(()), Ok(conn)) = (moved, Self::open_file(&path)) {
                    return Store { conn, problem: Some(words) };
                }
                "Your moments could not be read. They were left as they are, and nothing new is kept.".to_string()
            }
        };
        let conn = SqliteConn::open(None).expect("sqlite in memory");
        conn.exec_batch(TABLES).expect("tables in memory");
        Store { conn, problem: Some(problem) }
    }

    fn open_file(path: &Path) -> Result<SqliteConn, Trouble> {
        let trouble = |why: String| if why.contains("not a database") || why.contains("malformed") { Trouble::Broken } else { Trouble::Busy(why) };
        let conn = SqliteConn::open(Some(path)).map_err(trouble)?;
        let shape = conn.query_i64("PRAGMA user_version").map_err(trouble)?;
        if shape > SHAPE {
            return Err(Trouble::Newer);
        }
        conn.exec_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;").map_err(trouble)?;
        conn.exec_batch(TABLES).map_err(trouble)?;
        conn.exec_batch(&format!("PRAGMA user_version={SHAPE}")).map_err(trouble)?;
        Ok(conn)
    }

    /// One statement with words in it.
    pub fn forget_history(&self, id: &str) -> Kept<()> {
        self.put("DELETE FROM before WHERE id = ?1", &[id])
    }

    fn put(&self, sql: &str, words: &[&str]) -> Kept<()> {
        let stmt = self.conn.prepare(sql)?;
        for (n, word) in words.iter().enumerate() {
            stmt.bind_text(n as i32 + 1, word)?;
        }
        stmt.step().map(|_| ())
    }

    fn all(&self, sql: &str, words: &[&str], columns: i32) -> Vec<Vec<String>> {
        let read = || -> Kept<Vec<Vec<String>>> {
            let stmt = self.conn.prepare(sql)?;
            for (n, word) in words.iter().enumerate() {
                stmt.bind_text(n as i32 + 1, word)?;
            }
            let mut rows = Vec::new();
            while stmt.step()? {
                rows.push((0..columns).map(|column| stmt.col_string(column)).collect());
            }
            Ok(rows)
        };
        read().unwrap_or_else(|why| {
            eprintln!("xdive-service: {FILE}: {why}");
            Vec::new()
        })
    }

    fn at_once(&self, work: impl FnOnce() -> Kept<()>) -> Kept<()> {
        self.conn.exec_batch("BEGIN IMMEDIATE")?;
        let done = work();
        self.conn.exec_batch(if done.is_ok() { "COMMIT" } else { "ROLLBACK" })?;
        done
    }
}

impl keeper::Store for Store {
    fn mine(&self) -> BTreeMap<String, Mine> {
        self.all("SELECT id, held FROM mine", &[], 2).into_iter().filter_map(|row| Some((row[0].clone(), read(&row[1])?))).collect()
    }

    fn keep_mine(&mut self, id: &str, before: Option<&Mine>, now: &Mine) -> Kept<()> {
        self.at_once(|| {
            let before = before.map(|mine| mine.to_value().to_string()).unwrap_or_default();
            self.put("INSERT INTO before (id, held) VALUES (?1, ?2)", &[id, &before])?;
            self.put(&format!("DELETE FROM before WHERE id = ?1 AND seq NOT IN (SELECT seq FROM before WHERE id = ?1 ORDER BY seq DESC LIMIT {STEPS_BACK})"), &[id])?;
            self.put("INSERT INTO mine (id, held) VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET held = ?2", &[id, &now.to_value().to_string()])
        })
    }

    fn step_back(&mut self, id: &str) -> Kept<Option<Option<Mine>>> {
        let last = self.all("SELECT seq, held FROM before WHERE id = ?1 ORDER BY seq DESC LIMIT 1", &[id], 2).pop();
        let Some([seq, held]) = last.and_then(|row| <[String; 2]>::try_from(row).ok()) else { return Ok(None) };
        self.at_once(|| {
            self.put("DELETE FROM before WHERE seq = CAST(?1 AS INTEGER)", &[&seq])?;
            match held.as_str() {
                "" => self.put("DELETE FROM mine WHERE id = ?1", &[id]),
                held => self.put("INSERT INTO mine (id, held) VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET held = ?2", &[id, held]),
            }
        })?;
        Ok(Some(read(&held)))
    }

    fn boxes(&self, row: &str) -> Map<String, Value> {
        let mut boxes = Map::new();
        for held in self.all("SELECT name, who, number FROM boxes WHERE row = ?1", &[row], 3) {
            let Ok(number) = held[2].parse::<f64>() else { continue };
            let number = keeper::whole(number);
            if held[1].is_empty() {
                boxes.insert(held[0].clone(), number);
            } else if let Value::Object(people) = boxes.entry(held[0].clone()).or_insert_with(|| json!({})) {
                people.insert(held[1].clone(), number);
            }
        }
        boxes
    }

    fn keep_box(&mut self, row: &str, name: &str, who: &str, number: f64) -> Kept<()> {
        self.put("INSERT INTO boxes (row, name, who, number) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (row, name, who) DO UPDATE SET number = ?4", &[row, name, who, &number.to_string()])
    }

    fn staying(&self) -> Vec<(String, Value)> {
        let read = |row: Vec<String>| Some((row[0].clone(), serde_json::from_str(&row[1]).ok()?));
        self.all("SELECT run_key, held FROM staying ORDER BY rowid", &[], 2).into_iter().filter_map(read).collect()
    }

    fn stays(&mut self, run_key: &str, held: Option<&Value>) -> Kept<()> {
        match held {
            Some(held) => self.put("INSERT INTO staying (run_key, held) VALUES (?1, ?2) ON CONFLICT (run_key) DO UPDATE SET held = ?2", &[run_key, &held.to_string()]),
            None => self.put("DELETE FROM staying WHERE run_key = ?1", &[run_key]),
        }
    }

    fn kept(&self, name: &str) -> Value {
        self.all("SELECT held FROM kept WHERE name = ?1", &[name], 1).pop().and_then(|row| serde_json::from_str(&row[0]).ok()).unwrap_or_default()
    }

    fn keep(&mut self, name: &str, held: &Value) -> Kept<()> {
        self.put("INSERT INTO kept (name, held) VALUES (?1, ?2) ON CONFLICT (name) DO UPDATE SET held = ?2", &[name, &held.to_string()])
    }

    fn problem(&self) -> Option<String> {
        self.problem.clone()
    }
}

enum Trouble {
    Newer,
    Broken,
    Busy(String),
}
