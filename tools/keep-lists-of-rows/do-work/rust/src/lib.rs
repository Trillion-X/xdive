//! A person's lists on one computer: the AIs in a room, favourite moments, packs, friends. Nothing here knows any of them.
//!
//! A list has a label, a place among the lists, and maybe a colour, an icon and a room. A row has its own id, maybe a key
//! saying what it stands for (`ai:<canonical key>`, `friend:<id>`, `moment:<id>`; a group has none), a parent row, an
//! order, and maybe a name, colour, icon, `folded`, `pinned`. A group can also say what it is for (`says`), what you see when
//! you open its door (`place`) and which picture shows that (`picture`), and be `closed` to those who come by themselves. Lists are kept as Trillion's list records and rows as their
//! `values` (`order` is the same fractional key), so Trillion can read them as they are.
//!
//! Who is there is the caller's to say (`present`, keys in the order the screen had them). Whoever nobody placed shows
//! after the placed ones in that order and has no row. Giving such a one a name or a colour makes a row without an order,
//! so it stays where it was.
//!
//! One `change` is one step: all of it or none, with who did it and one sentence, and `undo` takes it back. `together` makes
//! one step of several.

pub mod order;
mod sqlite;

use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const STEPS_KEPT: usize = 50;
const VERSION: i64 = 1;
const NAME_CHARS: usize = 200;
const SENTENCE_CHARS: usize = 300;
const SCHEMA: [&str; 6] = [
    "BEGIN IMMEDIATE",
    "CREATE TABLE IF NOT EXISTS lists (id TEXT PRIMARY KEY, record TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS rows (list TEXT NOT NULL, id TEXT NOT NULL, record TEXT NOT NULL, PRIMARY KEY (list, id)) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS steps (n INTEGER PRIMARY KEY AUTOINCREMENT, who TEXT NOT NULL, whose TEXT NOT NULL, says TEXT NOT NULL, at_ms INTEGER NOT NULL, lists TEXT NOT NULL, changes TEXT NOT NULL)",
    "PRAGMA user_version = 1",
    "COMMIT",
];
/// Steps that were taken back, with what brings each one again. Not in `SCHEMA`: files from before have none.
const UNDONE: &str = "CREATE TABLE IF NOT EXISTS undone (n INTEGER PRIMARY KEY, who TEXT NOT NULL, whose TEXT NOT NULL, says TEXT NOT NULL, at_ms INTEGER NOT NULL, lists TEXT NOT NULL, changes TEXT NOT NULL)";

/// What a row says in words of its own: its name, how it looks, and of a group what it is for, what you see when you open its
/// door, and the picture of that. Each with its label in Trillion.
const TEXTS: [(&str, &str); 6] =
    [("name", "Name"), ("colour", "Colour"), ("icon", "Icon"), ("says", "What it is for"), ("place", "What you see there"), ("picture", "Picture")];

/// The verbs that say yes or no about a row, each with the field it says it in.
const YES_OR_NO: [(&str, &str); 3] = [("fold", "folded"), ("pin", "pinned"), ("close", "closed")];

#[derive(Clone, Debug, Default, PartialEq)]
struct Row {
    key: Option<String>,
    parent: Option<String>,
    order: Option<String>,
    /// Its name, its colour and the others of `TEXTS`.
    texts: BTreeMap<&'static str, String>,
    folded: bool,
    pinned: bool,
    also: bool,
    /// A group nobody who comes by itself is put into. Who puts them there has to look: `arrive` goes where it is told.
    closed: bool,
    /// Fields somebody else added to the record. They stay.
    more: Map<String, Value>,
}

fn take(from: &mut Map<String, Value>, field: &str) -> Option<String> {
    from.remove(field).and_then(|value| value.as_str().map(String::from))
}

fn put_text(into: &mut Map<String, Value>, field: &str, text: &Option<String>) {
    if let Some(text) = text {
        into.insert(field.into(), json!(text));
    }
}

impl Row {
    /// The `values` of its Trillion record: a link is a list of row ids, and there is no yes-or-no kind.
    fn values(&self) -> Value {
        let mut out = self.more.clone();
        out.extend(self.texts.iter().map(|(field, text)| (field.to_string(), json!(text))));
        for (field, text) in [("key", &self.key), ("order", &self.order)] {
            put_text(&mut out, field, text);
        }
        if let Some(parent) = &self.parent {
            out.insert("parent".into(), json!([parent]));
        }
        for (field, yes) in [("folded", self.folded), ("pinned", self.pinned), ("also", self.also), ("closed", self.closed)] {
            if yes {
                out.insert(field.into(), json!(1));
            }
        }
        Value::Object(out)
    }

    fn read(values: &Value) -> Option<Row> {
        let mut more = values.as_object()?.clone();
        let parent = more.remove("parent").and_then(|value| value.get(0).and_then(Value::as_str).map(String::from));
        Some(Row {
            parent,
            key: take(&mut more, "key"),
            order: take(&mut more, "order"),
            texts: TEXTS.iter().filter_map(|(field, _)| Some((*field, take(&mut more, field)?))).collect(),
            folded: more.remove("folded").is_some_and(|value| value == 1),
            pinned: more.remove("pinned").is_some_and(|value| value == 1),
            also: more.remove("also").is_some_and(|value| value == 1),
            closed: more.remove("closed").is_some_and(|value| value == 1),
            more,
        })
    }

    fn name(&self) -> Option<&String> {
        self.texts.get("name")
    }

    /// Takes over the texts that `said` has. An empty one is taken off.
    fn say(&mut self, said: &Value) -> Result<(), String> {
        for (field, _) in TEXTS.iter().filter(|(field, _)| said[*field].is_string()) {
            match text(said, field)? {
                Some(text) => self.texts.insert(field, text),
                None => self.texts.remove(field),
            };
        }
        Ok(())
    }

    /// Says nothing but what it stands for, which is the same as not being there.
    fn plain(&self) -> bool {
        *self == Row { key: self.key.clone(), ..Row::default() }
    }

    /// How screens and AIs read it.
    fn shown(&self, id: &str) -> Map<String, Value> {
        let mut out = Map::from_iter([("id".to_string(), json!(id)), ("folded".to_string(), json!(self.folded)), ("pinned".to_string(), json!(self.pinned))]);
        out.extend(self.texts.iter().map(|(field, text)| (field.to_string(), json!(text))));
        for (field, text) in [("key", &self.key), ("parent", &self.parent), ("order", &self.order)] {
            put_text(&mut out, field, text);
        }
        for (field, yes) in [("also", self.also), ("closed", self.closed)] {
            if yes {
                out.insert(field.into(), json!(true));
            }
        }
        out
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Head {
    label: String,
    order: Option<String>,
    colour: Option<String>,
    icon: Option<String>,
    room: Option<String>,
}

impl Head {
    /// Its Trillion list record.
    fn record(&self, id: &str) -> Value {
        let field = |name: &str, label: &str, kind: &str| json!({ "id": name, "label": label, "kind": kind });
        let mut fields: Vec<Value> = TEXTS.iter().map(|(name, label)| field(name, label, "text")).collect();
        fields.extend([
            field("key", "Key", "text"),
            json!({ "id": "parent", "label": "Inside", "kind": "link", "links_to": id, "max_links": 1 }),
            field("order", "Order", "text"), field("folded", "Folded", "number"), field("pinned", "Pinned", "number"), field("also", "Also here", "number"),
            field("closed", "Closed to newcomers", "number"),
        ]);
        let mut out = json!({
            "label": self.label,
            "row_type": id,
            "title_field": "name",
            "fields": fields,
            "indexes": [{ "name": "manual_order", "fields": ["order"] }],
            "ordering": { "index": "manual_order" },
        });
        if let Value::Object(map) = &mut out {
            for (name, text) in [("order", &self.order), ("colour", &self.colour), ("icon", &self.icon), ("room", &self.room)] {
                put_text(map, name, text);
            }
        }
        out
    }

    fn read(record: &Value) -> Option<Head> {
        let text = |field: &str| record[field].as_str().map(String::from);
        Some(Head { label: text("label")?, order: text("order"), colour: text("colour"), icon: text("icon"), room: text("room") })
    }

    fn shown(&self, id: &str) -> Value {
        let mut out = Map::from_iter([("id".to_string(), json!(id)), ("label".to_string(), json!(self.label))]);
        for (field, text) in [("order", &self.order), ("colour", &self.colour), ("icon", &self.icon), ("room", &self.room)] {
            put_text(&mut out, field, text);
        }
        Value::Object(out)
    }
}

#[derive(Default)]
struct List {
    head: Head,
    rows: HashMap<String, Row>,
}

/// What one step touched, as it was before. It is how a step is written, taken back, and dropped when writing fails.
#[derive(Default)]
struct Edit {
    heads: BTreeMap<String, Option<Head>>,
    rows: BTreeMap<(String, String), Option<Row>>,
    /// Rows (such as a holding folder made alongside other moves) that stay on undo if anything is still inside them.
    keep_if_nonempty: BTreeSet<(String, String)>,
}

/// What one step did. Empty when nothing changed: then nothing was written and there is nothing to tell.
#[derive(Debug, Default)]
pub struct Changed {
    pub step: Option<i64>,
    pub by: String,
    pub says: String,
    pub whose: String,
    pub lists: Vec<Value>,
    pub gone_lists: Vec<String>,
    pub rows: Vec<Value>,
    pub gone: Vec<Value>,
    /// The ids of the rows that `add`, `also` and `group` were about.
    pub made: Vec<String>,
    /// `(list, key)` pairs whose rows actually changed in this step (used to track reverted/redone keys on undo/redo).
    pub touched_keys: Vec<(String, String)>,
}

impl Changed {
    pub fn is_empty(&self) -> bool {
        self.lists.is_empty() && self.gone_lists.is_empty() && self.rows.is_empty() && self.gone.is_empty()
    }

    pub fn json(&self) -> Value {
        json!({ "step": self.step, "by": self.by, "says": self.says, "lists": self.lists, "gone_lists": self.gone_lists, "rows": self.rows, "gone": self.gone })
    }
}

/// Who asks for a change, of which list, and what is around.
pub struct Ask<'a> {
    pub list: &'a str,
    pub by: &'a str,
    /// Stays when `by` changes its name. `newest_by` finds its steps by it.
    pub whose: &'a str,
    /// The keys that are there now, in the order the screen had them.
    pub present: &'a [String],
    /// The key something goes by now, when it is another than this one.
    pub same: &'a dyn Fn(&str) -> Option<String>,
    /// For a list that isn't there yet.
    pub label: &'a str,
    pub room: Option<&'a str>,
}

enum Spot {
    Before(String),
    After(String),
    Into(Option<String>),
}

enum How<'a> {
    /// A step of whose.
    Step(&'a str),
    /// Not something a person did, so not something to undo.
    Quiet,
    /// Quietly added to an existing step's changes (keeping its words and number).
    Join { step: i64, list: String, id: String },
    /// This step was taken back.
    Undid(i64),
    /// It was, and is done again.
    Redid(i64),
}

pub struct Lists {
    db: sqlite::Db,
    lists: BTreeMap<String, List>,
    file: PathBuf,
    problem: Option<String>,
}

enum Unusable {
    Now(String),
    ForGood(String),
}

impl From<sqlite::Problem> for Unusable {
    fn from(problem: sqlite::Problem) -> Self {
        if problem.passing {
            Unusable::Now(format!("The lists can't be opened just now: {}.", problem.words))
        } else {
            Unusable::ForGood(format!("Your lists file is damaged ({}).", problem.words))
        }
    }
}

fn broken() -> Unusable {
    Unusable::ForGood("Your lists file is damaged.".into())
}

fn words(problem: sqlite::Problem) -> String {
    format!("The lists couldn't be saved: {}.", problem.words)
}

fn now() -> std::time::Duration {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default()
}

/// Every row's place must lead to the top. A row whose parent is gone, or that is inside itself, goes to the top.
fn lead_to_the_top(rows: &mut HashMap<String, Row>) {
    let lost: Vec<String> = rows.keys().filter(|id| {
        let mut at = rows[*id].parent.as_ref();
        for _ in 0..=rows.len() {
            match at {
                None => return false,
                Some(parent) => match rows.get(parent) {
                    Some(row) => at = row.parent.as_ref(),
                    None => return rows[*id].parent.as_ref() == Some(parent),
                },
            }
        }
        true
    }).cloned().collect();
    for id in lost {
        if let Some(row) = rows.get_mut(&id) {
            row.parent = None;
        }
    }
}

/// An id that no row has, made from the key so that it is the same before and after the key gets a row.
fn free_id(rows: &HashMap<String, Row>, key: &str) -> String {
    // Trillion's row ids have no "/", and a seat's key holds a folder.
    let base = key.replace('/', "%2F");
    std::iter::once(base.clone()).chain((2..).map(|n| format!("{base}~{n}"))).find(|id| !rows.contains_key(id)).unwrap_or(base)
}

/// Siblings read: pinned first, then the placed ones by their order, then the others in the order the screen had them.
type Rank<'a> = (bool, bool, &'a str, usize, String);

fn rank<'a>(row: &'a Row, id: &str, at: &HashMap<&str, usize>) -> Rank<'a> {
    let seen = match &row.order {
        Some(_) => 0,
        None => row.key.as_deref().and_then(|key| at.get(key)).copied().unwrap_or(usize::MAX),
    };
    (!row.pinned, row.order.is_none(), row.order.as_deref().unwrap_or(""), seen, id.to_string())
}

fn canonical(keys: &[String], same: &dyn Fn(&str) -> Option<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    keys.iter().map(|key| same(key).unwrap_or_else(|| key.clone())).filter(|key| seen.insert(key.clone())).collect()
}

fn text(args: &Value, field: &str) -> Result<Option<String>, String> {
    let given = args[field].as_str().map(str::trim).filter(|text| !text.is_empty());
    let most = if matches!(field, "says" | "place") { SENTENCE_CHARS } else { NAME_CHARS };
    match given {
        Some(text) if text.chars().count() > most => Err(format!("The {field} is longer than {most} characters.")),
        given => Ok(given.map(String::from)),
    }
}

/// `"rows": [...]` or `"row": "..."`.
fn handles(args: &Value) -> Vec<String> {
    match (&args["rows"], &args["row"]) {
        (Value::Array(rows), _) => rows.iter().filter_map(|row| row.as_str().map(String::from)).collect(),
        (_, Value::String(row)) => vec![row.clone()],
        _ => Vec::new(),
    }
}

impl Lists {
    /// Opens the lists in `path`. A file from a newer version or a damaged one is left alone, and the lists are kept
    /// beside it; `problem` says so.
    pub fn open(path: &Path) -> Result<Lists, String> {
        let mut why = None;
        for n in 0..100 {
            let file = if n == 0 { path.to_path_buf() } else { path.with_extension(format!("beside-{n}.sqlite")) };
            match Self::read_file(&file) {
                Ok(mut lists) => {
                    lists.problem = why.map(|why| format!("{why} It is left as it is at {}. These lists are kept beside it, in {}.", path.display(), file.display()));
                    return Ok(lists);
                }
                Err(Unusable::Now(words)) => return Err(words),
                Err(Unusable::ForGood(words)) => {
                    why.get_or_insert(words);
                }
            }
        }
        Err(why.unwrap_or_default())
    }

    fn read_file(file: &Path) -> Result<Lists, Unusable> {
        let mut lists: BTreeMap<String, List> = BTreeMap::new();
        let mut ours = false;
        if file.exists() {
            // Looked at without writing, so that a file that can't be read stays exactly as it was.
            let db = sqlite::Db::open(file, sqlite::READ)?;
            let version: i64 = db.run("PRAGMA user_version", &[])?.first().and_then(|row| row[0].parse().ok()).ok_or_else(broken)?;
            if version > VERSION {
                return Err(Unusable::ForGood("Your lists were saved by a newer version.".into()));
            }
            ours = version == VERSION;
            if ours {
                if db.run("PRAGMA quick_check", &[])?.first().is_none_or(|row| row[0] != "ok") {
                    return Err(broken());
                }
                let parse = |text: &str| serde_json::from_str::<Value>(text).map_err(|_| broken());
                for row in db.run("SELECT id, record FROM lists", &[])? {
                    let head = Head::read(&parse(&row[1])?).ok_or_else(broken)?;
                    lists.insert(row[0].clone(), List { head, rows: HashMap::new() });
                }
                for row in db.run("SELECT list, id, record FROM rows", &[])? {
                    let values = Row::read(&parse(&row[2])?).ok_or_else(broken)?;
                    lists.get_mut(&row[0]).ok_or_else(broken)?.rows.insert(row[1].clone(), values);
                }
                db.run("SELECT n, who, whose, says, at_ms, lists, changes FROM steps LIMIT 0", &[])?;
            } else if !db.run("SELECT 1 FROM sqlite_master LIMIT 1", &[])?.is_empty() {
                return Err(broken());
            }
        }
        let db = sqlite::Db::open(file, sqlite::WRITE)?;
        db.run("PRAGMA journal_mode = WAL", &[])?;
        db.run("PRAGMA synchronous = NORMAL", &[])?;
        if !ours {
            for sql in SCHEMA {
                db.run(sql, &[])?;
            }
        }
        db.run(UNDONE, &[])?;
        for list in lists.values_mut() {
            lead_to_the_top(&mut list.rows);
        }
        Ok(Lists { db, lists, file: file.to_path_buf(), problem: None })
    }

    /// Set when the file that was there couldn't be used.
    pub fn problem(&self) -> Option<&str> {
        self.problem.as_deref()
    }

    pub fn file(&self) -> &Path {
        &self.file
    }

    fn row(&self, list: &str, id: &str) -> Option<&Row> {
        self.lists.get(list)?.rows.get(id)
    }

    /// The list must be there.
    fn set(&mut self, edit: &mut Edit, list: &str, id: &str, row: Option<Row>) {
        let Some(rows) = self.lists.get_mut(list).map(|list| &mut list.rows) else { return };
        let before = match row {
            Some(row) => rows.insert(id.to_string(), row),
            None => rows.remove(id),
        };
        edit.rows.entry((list.to_string(), id.to_string())).or_insert(before);
    }

    /// A list goes only after its rows.
    fn set_head(&mut self, edit: &mut Edit, list: &str, head: Option<Head>) {
        let before = match head {
            Some(head) => match self.lists.get_mut(list) {
                Some(there) => Some(std::mem::replace(&mut there.head, head)),
                None => {
                    self.lists.insert(list.to_string(), List { head, rows: HashMap::new() });
                    None
                }
            },
            None => self.lists.remove(list).map(|list| list.head),
        };
        edit.heads.entry(list.to_string()).or_insert(before);
    }

    fn new_head(&self, label: &str, room: Option<&str>) -> Head {
        let last = self.lists.values().filter_map(|list| list.head.order.as_deref()).max();
        Head { label: label.to_string(), order: order::between(last, None), room: room.map(String::from), ..Head::default() }
    }

    fn revert(&mut self, edit: Edit) {
        for (list, head) in &edit.heads {
            if let Some(head) = head {
                self.lists.entry(list.clone()).or_default().head = head.clone();
            }
        }
        for ((list, id), row) in edit.rows {
            if let Some(there) = self.lists.get_mut(&list) {
                match row {
                    Some(row) => there.rows.insert(id, row),
                    None => there.rows.remove(&id),
                };
            }
        }
        for (list, head) in edit.heads {
            if head.is_none() {
                self.lists.remove(&list);
            }
        }
    }

    /// After a move, a merge or an undo, keep one place per group. The own row always wins.
    fn settle(&mut self, edit: &mut Edit, list: &str) {
        let Some(rows) = self.lists.get(list).map(|there| &there.rows) else { return };
        if !rows.values().any(|row| row.also) { return }
        let mut own = HashSet::new();
        let mut places = HashSet::new();
        for row in rows.values().filter(|row| !row.also) {
            own.insert(row.key.clone());
            places.insert((row.key.clone(), row.parent.clone()));
        }
        // Only a promotion needs the full reading order. Otherwise compare just the extra places.
        let mut extras: Vec<_> = rows.iter().filter(|(_, row)| row.also).collect();
        let ids: Vec<String> = if extras.iter().any(|(_, row)| !own.contains(&row.key)) {
            self.show(list, &[], &|_| None).iter().filter(|row| row["also"] == true)
                .filter_map(|row| row["id"].as_str().map(String::from)).collect()
        } else {
            extras.sort_by_key(|(id, row)| (!row.pinned, &row.order, *id));
            extras.into_iter().map(|(id, _)| id.clone()).collect()
        };
        for id in &ids {
            let Some(row) = self.row(list, id) else { continue };
            let group = row.parent.as_deref().and_then(|id| self.row(list, id));
            if !group.is_some_and(|parent| parent.key.is_none()) || !places.insert((row.key.clone(), row.parent.clone())) {
                self.set(edit, list, id, None);
            } else if own.insert(row.key.clone()) {
                // What its first place said of it, its name and colour, goes along.
                let was = edit.rows.iter().filter(|((of, _), _)| of == list).filter_map(|(_, before)| before.as_ref()).find(|was| !was.also && was.key == row.key);
                let mut texts = was.map(|was| was.texts.clone()).unwrap_or_default();
                texts.extend(row.texts.clone());
                let row = Row { also: false, texts, ..row.clone() };
                self.set(edit, list, id, Some(row));
            }
        }
    }

    /// Writes what really changed, all or nothing.
    fn save(&mut self, mut edit: Edit, by: &str, says: String, how: How) -> Result<Changed, String> {
        if !matches!(how, How::Step(_)) {
            for list in edit.rows.keys().map(|(list, _)| list.clone()).collect::<HashSet<_>>() {
                self.settle(&mut edit, &list);
            }
        }
        edit.rows.retain(|(list, id), before| self.row(list, id) != before.as_ref());
        edit.heads.retain(|list, before| self.lists.get(list).map(|list| &list.head) != before.as_ref());
        if edit.rows.is_empty() && edit.heads.is_empty() && !matches!(how, How::Undid(_) | How::Redid(_)) {
            return Ok(Changed::default());
        }
        let written = self.db.run("BEGIN IMMEDIATE", &[]).and_then(|_| self.write(&edit, by, &says, &how)).and_then(|step| self.db.run("COMMIT", &[]).map(|_| step));
        let step = match written {
            Ok(step) => step,
            Err(problem) => {
                let _ = self.db.run("ROLLBACK", &[]);
                self.revert(edit);
                return Err(words(problem));
            }
        };
        let whose = match &how {
            How::Step(whose) => (*whose).to_string(),
            _ => String::new(),
        };
        let mut changed = Changed { step, by: by.to_string(), says, whose, ..Changed::default() };
        for ((list, id), before) in &edit.rows {
            if let Some(key) = self.row(list, id).and_then(|row| row.key.as_deref()).or_else(|| before.as_ref().and_then(|row| row.key.as_deref())) {
                changed.touched_keys.push((list.clone(), key.to_string()));
            }
        }
        for list in edit.heads.keys() {
            match self.lists.get(list) {
                Some(there) => changed.lists.push(there.head.shown(list)),
                None => changed.gone_lists.push(list.clone()),
            }
        }
        for (list, id) in edit.rows.keys() {
            match self.row(list, id) {
                Some(row) => {
                    let mut shown = row.shown(id);
                    shown.insert("list".into(), json!(list));
                    changed.rows.push(Value::Object(shown));
                }
                None => changed.gone.push(json!({ "list": list, "id": id })),
            }
        }
        Ok(changed)
    }

    fn write(&self, edit: &Edit, by: &str, says: &str, how: &How) -> Result<Option<i64>, sqlite::Problem> {
        // A list written by an older version needs the new fields when a row first uses one.
        let uses_new = |row: &Row| row.also || row.closed || ["says", "place", "picture"].iter().any(|field| row.texts.contains_key(field));
        let added = edit.rows.iter().filter(|((list, id), was)| !was.as_ref().is_some_and(uses_new) && self.row(list, id).is_some_and(uses_new));
        for list in edit.heads.keys().chain(added.map(|((list, _), _)| list)).collect::<HashSet<_>>() {
            match self.lists.get(list) {
                Some(there) => self.db.run("INSERT OR REPLACE INTO lists VALUES (?1, ?2)", &[list, &there.head.record(list).to_string()])?,
                None => self.db.run("DELETE FROM lists WHERE id = ?1", &[list])?,
            };
        }
        for (list, id) in edit.rows.keys() {
            match self.row(list, id) {
                Some(row) => self.db.run("INSERT OR REPLACE INTO rows VALUES (?1, ?2, ?3)", &[list, id, &row.values().to_string()])?,
                None => self.db.run("DELETE FROM rows WHERE list = ?1 AND id = ?2", &[list, id])?,
            };
        }
        // What was before, and what is now.
        let changes = || {
            let heads: Vec<Value> = edit.heads.iter().map(|(list, before)| {
                json!([list, before.as_ref().map(|head| head.record(list)), self.lists.get(list).map(|there| there.head.record(list))])
            }).collect();
            let rows: Vec<Value> = edit.rows.iter().map(|((list, id), before)| {
                json!([list, id, before.as_ref().map(Row::values), self.row(list, id).map(Row::values)])
            }).collect();
            let mut out = json!({ "heads": heads, "rows": rows });
            if !edit.keep_if_nonempty.is_empty() {
                let keep: Vec<Value> = edit.keep_if_nonempty.iter().map(|(list, id)| json!([list, id])).collect();
                out["keep_if_nonempty"] = Value::Array(keep);
            }
            out.to_string()
        };
        // Taken back or done again, a step keeps its number, and next to it stands what turns it round once more.
        let turned = |n: &i64, from: &str, to: &str| {
            let n = n.to_string();
            self.db.run(&format!("INSERT OR REPLACE INTO {to} SELECT n, who, whose, says, at_ms, lists, ?2 FROM {from} WHERE n = ?1"), &[&n, &changes()])?;
            self.db.run(&format!("DELETE FROM {from} WHERE n = ?1"), &[&n])?;
            self.db.run(&format!("DELETE FROM {to} WHERE n NOT IN (SELECT n FROM {to} ORDER BY n DESC LIMIT {STEPS_KEPT})"), &[])
        };
        match how {
            How::Quiet => Ok(None),
            How::Join { step, list, id } => {
                let n = step.to_string();
                if let Some(existing) = self.db.run("SELECT lists, changes FROM steps WHERE n = ?1", &[&n])?.into_iter().next() {
                    let merged = self.merge_row_changes(&existing[1], edit, list, id);
                    let mut touched = existing[0].clone();
                    for item in edit.heads.keys().chain(edit.rows.keys().map(|(l, _)| l)) {
                        let marker = format!("\n{item}\n");
                        if !touched.contains(&marker) {
                            if touched.is_empty() {
                                touched.push('\n');
                            }
                            touched.push_str(item);
                            touched.push('\n');
                        }
                    }
                    self.db.run("UPDATE steps SET lists = ?1, changes = ?2 WHERE n = ?3", &[&touched, &merged, &n])?;
                }
                Ok(None)
            }
            How::Undid(n) => turned(n, "steps", "undone").map(|_| None),
            How::Redid(n) => turned(n, "undone", "steps").map(|_| Some(*n)),
            How::Step(whose) => {
                let touched: HashSet<&String> = edit.heads.keys().chain(edit.rows.keys().map(|(list, _)| list)).collect();
                let touched = touched.iter().fold("\n".to_string(), |all, list| all + list + "\n");
                self.db.run("INSERT INTO steps (who, whose, says, at_ms, lists, changes) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    &[by, whose, says, &now().as_millis().to_string(), &touched, &changes()])?;
                let step = self.db.run("SELECT last_insert_rowid()", &[])?.first().and_then(|row| row[0].parse().ok());
                self.db.run(&format!("DELETE FROM steps WHERE n NOT IN (SELECT n FROM steps ORDER BY n DESC LIMIT {STEPS_KEPT})"), &[])?;
                Ok(step)
            }
        }
    }

    /// One call, one step. Verbs: add, also, move, name, colour, icon, fold, pin, close, group, ungroup, remove.
    pub fn change(&mut self, verb: &str, args: &Value, ask: &Ask) -> Result<Changed, String> {
        let (mut changed, made) = self.together(ask, |step| step.run(verb, args))?;
        changed.made = made;
        Ok(changed)
    }

    /// One step of as many verbs as `work` runs: all of them or, when it fails, none. It gives the sentence without who,
    /// and whatever else the caller wants back.
    pub fn together<T>(&mut self, ask: &Ask, work: impl FnOnce(&mut Step) -> Result<(String, T), String>) -> Result<(Changed, T), String> {
        // A list's id is also its row type in Trillion, which takes no other.
        let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
        if !(ask.list.len() <= 64 && ask.list.bytes().next().is_some_and(plain) && ask.list.bytes().all(|b| plain(b) || b == b'-')) {
            return Err("A list's id is small letters, numbers and \"-\".".into());
        }
        let mut step = Step::new(self, ask);
        let outcome = work(&mut step);
        let edit = std::mem::take(&mut step.edit);
        match outcome {
            Ok((says, value)) => Ok((self.save(edit, ask.by, format!("{} {says}", ask.by), How::Step(ask.whose))?, value)),
            Err(refused) => {
                self.revert(edit);
                Err(refused)
            }
        }
    }

    /// The newest step of `whose` that can still be taken back; with `list`, the newest one that touched it.
    pub fn newest_by(&self, whose: &str, list: Option<&str>) -> Option<i64> {
        let inside = list.map(|list| format!("\n{list}\n")).unwrap_or_default();
        let found = self.db.run("SELECT n FROM steps WHERE whose = ?1 AND (?2 = '' OR instr(lists, ?2) > 0) ORDER BY n DESC LIMIT 1", &[whose, &inside]).ok()?;
        found.first()?.first()?.parse().ok()
    }

    /// The keys that are pinned in any list, each once.
    pub fn pinned(&self) -> BTreeSet<&str> {
        self.lists.values().flat_map(|list| list.rows.values()).filter(|row| row.pinned).filter_map(|row| row.key.as_deref()).collect()
    }

    /// Follows keys that changed, in one list or in all. A row stays where it is, and two rows of what turned out to be
    /// one become one.
    pub fn rekey(&mut self, list: Option<&str>, same: &dyn Fn(&str) -> Option<String>) -> Result<Changed, String> {
        let moved: Vec<(String, String, String)> = self.lists.iter().filter(|(id, _)| list.is_none_or(|wanted| wanted == id.as_str()))
            .flat_map(|(list, there)| there.rows.iter().filter_map(move |(id, row)| {
                let key = row.key.as_deref()?;
                Some((list.clone(), id.clone(), same(key).filter(|new| new != key)?))
            }))
            .collect();
        let mut edit = Edit::default();
        for (list, id, key) in moved {
            let ask = Ask { list: &list, by: "", whose: "", present: &[], same, label: "", room: None };
            let mut work = Step::new(self, &ask);
            work.edit = std::mem::take(&mut edit);
            work.becomes(&id, key);
            edit = std::mem::take(&mut work.edit);
        }
        self.save(edit, "", String::new(), How::Quiet)
    }

    fn merge_row_changes(&self, existing_json: &str, edit: &Edit, target_list: &str, target_id: &str) -> String {
        let Ok(mut parsed) = serde_json::from_str::<Value>(existing_json) else {
            return existing_json.to_string();
        };
        if !parsed["rows"].is_array() {
            parsed["rows"] = Value::Array(Vec::new());
        }
        let rows = parsed["rows"].as_array_mut().expect("rows array");
        for ((list, id), before) in &edit.rows {
            let before_val = before.as_ref().map(Row::values).unwrap_or(Value::Null);
            let after_val = self.row(list, id).map(Row::values).unwrap_or(Value::Null);
            if let Some(entry) = rows.iter_mut().find(|entry| entry[0] == list.as_str() && entry[1] == id.as_str()) {
                // Only advance `after` when nobody changed the row between the original step and now.
                if entry[3] == before_val {
                    entry[3] = after_val;
                }
            } else if list == target_list && id == target_id {
                rows.push(json!([list, id, before_val, after_val]));
            }
        }
        parsed.to_string()
    }

    /// Finds the newest undoable step that changed `starter`'s placement, and returns it only when `whose` made it and put `starter` in `group`.
    fn step_that_placed(&self, list: &str, starter: &str, group: &str, whose: &str, same: &dyn Fn(&str) -> Option<String>) -> Option<i64> {
        let starter_key = same(starter).unwrap_or_else(|| starter.to_string());
        let (starter_id, starter_row) = self
            .lists
            .get(list)?
            .rows
            .iter()
            .find(|(_, row)| !row.also && row.key.as_deref() == Some(starter_key.as_str()))?;
        if starter_row.parent.as_deref() != Some(group) {
            return None;
        }
        let inside = format!("\n{list}\n");
        let found = self
            .db
            .run("SELECT n, whose, changes FROM steps WHERE instr(lists, ?1) > 0 ORDER BY n DESC", &[&inside])
            .ok()?;
        for step in found {
            let Ok(changes) = serde_json::from_str::<Value>(&step[2]) else { continue };
            let Some(entry) = changes["rows"]
                .as_array()
                .and_then(|rows| rows.iter().find(|entry| entry[0] == list && entry[1] == starter_id.as_str()))
            else {
                continue;
            };
            let before = Row::read(&entry[2]);
            let after = Row::read(&entry[3]);
            let before_place = before.as_ref().map(|r| (&r.parent, &r.order, r.pinned));
            let after_place = after.as_ref().map(|r| (&r.parent, &r.order, r.pinned));
            if before_place == after_place {
                // Only non-placement fields (name, colour, folded) changed; keep looking for the placement step.
                continue;
            }
            if step[1] != whose {
                return None;
            }
            let after = after?;
            if after.parent.as_deref() == Some(group)
                && (&starter_row.parent, &starter_row.order, starter_row.pinned) == (&after.parent, &after.order, after.pinned)
            {
                return step[0].parse().ok();
            }
            return None;
        }
        None
    }

    /// Who came by itself goes first into `group`, unless somebody gave it a place already, also one outside every group. It is
    /// nobody's step: there is nothing to take back.
    pub fn arrive(&mut self, key: &str, group: &str, ask: &Ask) -> Result<Changed, String> {
        let mut work = Step::new(self, ask);
        let _ = work.arrive(key, group)?;
        let edit = std::mem::take(&mut work.edit);
        self.save(edit, "", String::new(), How::Quiet)
    }

    /// Like `arrive`, for a helper following `starter` into `group`. When `whose` placed `starter` into `group` in a step that
    /// can still be undone, the helper joins that step's changes (keeping its words and number).
    pub fn arrive_following(&mut self, key: &str, group: &str, starter: &str, whose: &str, ask: &Ask) -> Result<Changed, String> {
        let step = self.step_that_placed(ask.list, starter, group, whose, ask.same);
        let mut work = Step::new(self, ask);
        let id = work.find(key)?;
        if !work.arrive(key, group)? {
            return Ok(Changed::default());
        }
        let edit = std::mem::take(&mut work.edit);
        let how = match step {
            Some(step) => How::Join { step, list: ask.list.to_string(), id },
            None => How::Quiet,
        };
        self.save(edit, "", String::new(), how)
    }

    /// Takes back the newest step, or `step`; with `list`, the newest one that touched it. What somebody changed again
    /// since stays as they left it.
    pub fn undo(&mut self, step: Option<i64>, list: Option<&str>, by: &str) -> Result<Changed, String> {
        let wanted = step.map(|step| step.to_string()).unwrap_or_default();
        let inside = list.map(|list| format!("\n{list}\n")).unwrap_or_default();
        let found = self.db.run("SELECT n, whose, says, changes FROM steps WHERE (?1 = '' OR n = CAST(?1 AS INTEGER)) AND (?2 = '' OR instr(lists, ?2) > 0) ORDER BY n DESC LIMIT 1", &[&wanted, &inside])
            .map_err(words)?;
        let Some(found) = found.into_iter().next() else {
            return Err(if step.is_some() { "That step is no longer kept." } else { "There is nothing to undo." }.to_string());
        };
        let n: i64 = found[0].parse().map_err(|_| "That step can't be read.")?;
        self.turn(&found[3], by, format!("{by} undid: {}", found[2]), &found[1], How::Undid(n))
    }

    /// Does a step again that was taken back. It is the same step as before, and can be taken back again.
    pub fn redo(&mut self, step: i64, by: &str) -> Result<Changed, String> {
        let found = self.db.run("SELECT whose, says, changes FROM undone WHERE n = ?1", &[&step.to_string()]).map_err(words)?;
        let Some(found) = found.into_iter().next() else { return Err("That step can't be done again.".to_string()) };
        self.turn(&found[2], by, found[1].clone(), &found[0], How::Redid(step))
    }

    /// Gives everything in `changes` back what it had before them.
    fn turn(&mut self, changes: &str, by: &str, says: String, whose: &str, how: How) -> Result<Changed, String> {
        let changes: Value = serde_json::from_str(changes).map_err(|_| "That step can't be read.")?;
        let none = Vec::new();
        let heads: Vec<(&str, Option<Head>, Option<Head>)> = changes["heads"].as_array().unwrap_or(&none).iter()
            .filter_map(|change| Some((change[0].as_str()?, Head::read(&change[1]), Head::read(&change[2])))).collect();
        let keep_if_nonempty: BTreeSet<(String, String)> = changes["keep_if_nonempty"]
            .as_array()
            .unwrap_or(&none)
            .iter()
            .filter_map(|item| Some((item[0].as_str()?.to_string(), item[1].as_str()?.to_string())))
            .collect();
        let mut edit = Edit { keep_if_nonempty: keep_if_nonempty.clone(), ..Edit::default() };
        for (list, before, _) in &heads {
            if let (Some(before), false) = (before, self.lists.contains_key(*list)) {
                self.set_head(&mut edit, list, Some(before.clone()));
            }
        }
        let mut made = Vec::new();
        let mut back = Vec::new();
        // Undo promotions before giving a removed row its key back.
        let mut changes: Vec<_> = changes["rows"].as_array().unwrap_or(&none).iter().collect();
        changes.sort_by_key(|change| change[3].is_null());
        for change in changes {
            let (Some(list), Some(id)) = (change[0].as_str(), change[1].as_str()) else { continue };
            let (before, after) = (Row::read(&change[2]), Row::read(&change[3]));
            let current = self.row(list, id).cloned();
            let row = match (before, after, current) {
                (None, Some(after), Some(current)) if current == after => {
                    made.push((list.to_string(), id.to_string()));
                    continue;
                }
                (Some(before), None, None) => {
                    let taken = !before.also && before.key.is_some() && self.lists.get(list).is_some_and(|there| there.rows.values().any(|row| !row.also && row.key == before.key));
                    if taken {
                        continue;
                    }
                    before
                }
                (None, Some(after), _) if after.also => continue,
                // A promoted row somebody moved to the top cannot become an extra place again.
                (Some(before), Some(_), Some(row)) if before.also && !row.also && row.parent.is_none() => continue,
                (before, Some(after), Some(mut row)) => {
                    // A row the step itself made for a key said nothing before. What it said since stays.
                    let Some(before) = before.or_else(|| after.key.clone().map(|key| Row { key: Some(key), ..Row::default() })) else { continue };
                    // Where it is goes back as one thing, and only if nobody moved it since.
                    if (&row.parent, &row.order, row.pinned) == (&after.parent, &after.order, after.pinned) {
                        (row.parent, row.order, row.pinned) = (before.parent, before.order, before.pinned);
                    }
                    macro_rules! back { ($($field:ident),*) => { $( if row.$field == after.$field { row.$field = before.$field; } )* } }
                    back!(key, folded, also, closed);
                    for (field, _) in &TEXTS {
                        if row.texts.get(field) == after.texts.get(field) {
                            match before.texts.get(field) {
                                Some(text) => row.texts.insert(field, text.clone()),
                                None => row.texts.remove(field),
                            };
                        }
                    }
                    row
                }
                _ => continue,
            };
            back.push((list.to_string(), id.to_string()));
            self.set(&mut edit, list, id, Some(row));
        }
        // What went back may now sit in a group that is gone, or in itself: it stays where it was instead, or goes to the top.
        let mut again = true;
        while std::mem::take(&mut again) {
            for (list, id) in &back {
                let Some(there) = self.lists.get(list) else { continue };
                let Some(mut row) = there.rows.get(id).cloned() else { continue };
                let mut at = row.parent.clone();
                let mut steps = 0;
                while let Some(parent) = at {
                    steps += 1;
                    if &parent == id || steps > there.rows.len() || !there.rows.contains_key(&parent) {
                        let was = edit.rows.get(&(list.clone(), id.clone())).cloned().flatten();
                        let held = was.filter(|was| was.parent.as_ref().is_none_or(|parent| there.rows.contains_key(parent)));
                        (row.parent, row.order) = held.map_or((None, row.order.clone()), |was| (was.parent, was.order));
                        if there.rows.get(id) != Some(&row) {
                            self.set(&mut edit, list, id, Some(row));
                            again = true;
                        }
                        break;
                    }
                    at = there.rows[&parent].parent.clone();
                }
            }
        }
        // What the step made goes last, so what it took in has left first. What came into it since moves up.
        // Remove the extra places first, then keyed rows, then groups (so a holding folder sees whether anything stayed).
        made.sort_by_key(|(list, id)| {
            let row = self.row(list, id);
            (!row.is_some_and(|row| row.also), row.is_none_or(|row| row.key.is_none()))
        });
        for (list, id) in made {
            let ask = Ask { list: &list, by, whose: "", present: &[], same: &|_| None, label: "", room: None };
            let mut work = Step::new(self, &ask);
            work.edit = std::mem::take(&mut edit);
            let row = work.row(&id);
            let has_children = row.key.is_none()
                && work.rows().into_iter().flatten().any(|(_, other)| other.parent.as_deref() == Some(id.as_str()));
            if has_children && keep_if_nonempty.contains(&(list.clone(), id.clone())) {
                // Keep a holding folder when something else is still inside it.
            } else if !row.also && row.key.is_some() && work.rows().into_iter().flatten().any(|(_, other)| other.also && other.key == row.key) {
                work.put(&id, Row { key: row.key, ..Row::default() });
            } else {
                work.lift(&id, true);
            }
            edit = std::mem::take(&mut work.edit);
        }
        // A row that says nothing is none, unless the same thing also stands somewhere else or something is inside it.
        for (list, id) in &back {
            let Some(rows) = self.lists.get(list).map(|there| &there.rows) else { continue };
            let is_none = |row: &Row| row.key.is_some() && row.plain() && !rows.values().any(|other| (other.also && other.key == row.key) || other.parent.as_ref() == Some(id));
            if rows.get(id).is_some_and(is_none) {
                self.set(&mut edit, list, id, None);
            }
        }
        for (list, before, after) in &heads {
            let Some(there) = self.lists.get(*list) else { continue };
            if after.as_ref() == Some(&there.head) && (before.is_some() || there.rows.is_empty()) {
                self.set_head(&mut edit, list, before.clone());
            }
        }
        let mut changed = self.save(edit, by, says, how)?;
        changed.whose = whose.to_string();
        Ok(changed)
    }

    /// Every list, in order.
    pub fn lists(&self) -> Vec<Value> {
        let mut all: Vec<(&String, &List)> = self.lists.iter().collect();
        all.sort_by(|a, b| (&a.1.head.order, a.0).cmp(&(&b.1.head.order, b.0)));
        all.into_iter().map(|(id, list)| {
            let mut shown = list.head.shown(id);
            shown["rows"] = json!(list.rows.len());
            shown
        }).collect()
    }

    /// The steps that can be taken back, newest first.
    pub fn steps(&self) -> Vec<Value> {
        let rows = self.db.run("SELECT n, who, says, at_ms FROM steps ORDER BY n DESC", &[]).unwrap_or_default();
        rows.iter().map(|row| json!({ "step": row[0].parse::<i64>().ok(), "by": row[1], "says": row[2], "at_ms": row[3].parse::<i64>().ok() })).collect()
    }

    /// The rows of a list as they read, each with its `depth`. `present` are the keys there now, in the screen's order.
    pub fn show(&self, list: &str, present: &[String], same: &dyn Fn(&str) -> Option<String>) -> Vec<Value> {
        let none = HashMap::new();
        let rows = self.lists.get(list).map_or(&none, |list| &list.rows);
        let present = canonical(present, same);
        let at: HashMap<&str, usize> = present.iter().enumerate().map(|(n, key)| (key.as_str(), n)).collect();
        let have: HashSet<&str> = rows.values().filter_map(|row| row.key.as_deref()).collect();
        let unplaced: Vec<(String, Row)> = present.iter().filter(|key| !have.contains(key.as_str()))
            .map(|key| (free_id(rows, key), Row { key: Some(key.clone()), ..Row::default() })).collect();
        let mut under: HashMap<Option<String>, Vec<(Rank, &Row)>> = HashMap::new();
        for (id, row) in rows.iter().chain(unplaced.iter().map(|(id, row)| (id, row))) {
            under.entry(row.parent.clone()).or_default().push((rank(row, id, &at), row));
        }
        for siblings in under.values_mut() {
            siblings.sort_by(|a, b| b.0.cmp(&a.0));
        }
        let mut next: Vec<((Rank, &Row), usize)> = under.remove(&None).unwrap_or_default().into_iter().map(|row| (row, 0)).collect();
        let mut out = Vec::with_capacity(rows.len() + unplaced.len());
        while let Some((((.., id), row), depth)) = next.pop() {
            let mut shown = row.shown(&id);
            shown.insert("depth".into(), json!(depth));
            if let Some(children) = under.remove(&Some(id.clone())) {
                next.extend(children.into_iter().map(|child| (child, depth + 1)));
            }
            out.push(Value::Object(shown));
        }
        out
    }

    /// A list as Trillion keeps one: its list record and each row's `values`.
    pub fn as_trillion(&self, list: &str) -> Option<Value> {
        let there = self.lists.get(list)?;
        let mut rows: Vec<(&String, &Row)> = there.rows.iter().collect();
        rows.sort_by(|a, b| (&a.1.order, a.0).cmp(&(&b.1.order, b.0)));
        let mut record = there.head.record(list);
        record["id"] = json!(list);
        Some(json!({ "list": record, "rows": rows.into_iter().map(|(id, row)| json!({ "id": id, "values": row.values() })).collect::<Vec<_>>() }))
    }
}

/// One step being made in one list.
pub struct Step<'a> {
    lists: &'a mut Lists,
    ask: &'a Ask<'a>,
    edit: Edit,
    present: Vec<String>,
}

impl<'a> Step<'a> {
    fn new(lists: &'a mut Lists, ask: &'a Ask<'a>) -> Self {
        let present = canonical(ask.present, ask.same);
        Step { lists, ask, edit: Edit::default(), present }
    }

    fn rows(&self) -> Option<&HashMap<String, Row>> {
        self.lists.lists.get(self.ask.list).map(|list| &list.rows)
    }

    /// Who is there and has no row yet, with the id it will get.
    fn without_a_row(&self) -> Vec<(usize, String, &String)> {
        if self.present.is_empty() {
            return Vec::new();
        }
        let none = HashMap::new();
        let rows = self.rows().unwrap_or(&none);
        let have: HashSet<&str> = rows.values().filter_map(|row| row.key.as_deref()).collect();
        self.present.iter().enumerate().filter(|(_, key)| !have.contains(key.as_str())).map(|(n, key)| (n, free_id(rows, key), key)).collect()
    }

    fn row(&self, id: &str) -> Row {
        if let Some(row) = self.lists.row(self.ask.list, id) {
            return row.clone();
        }
        let key = self.without_a_row().into_iter().find(|(_, other, _)| other == id).map(|(.., key)| key.clone());
        Row { key, ..Row::default() }
    }

    /// The id of what `handle` names: a row's id, or what it stands for.
    fn find(&self, handle: &str) -> Result<String, String> {
        let key = (self.ask.same)(handle).unwrap_or_else(|| handle.to_string());
        if let Some(rows) = self.rows() {
            if rows.contains_key(handle) {
                return Ok(handle.to_string());
            }
            if let Some((id, _)) = rows.iter().find(|(_, row)| !row.also && row.key.as_deref().is_some_and(|k| k == key || k == handle)) {
                return Ok(id.clone());
            }
        }
        self.without_a_row().into_iter().find(|(_, id, other)| id == handle || **other == key).map(|(_, id, _)| id)
            .ok_or_else(|| format!("There is no row “{handle}” in this list."))
    }

    fn found(&self, args: &Value) -> Result<Vec<String>, String> {
        let ids: Vec<String> = handles(args).iter().map(|handle| self.find(handle)).collect::<Result<_, _>>()?;
        let mut seen = HashSet::new();
        Ok(ids.into_iter().filter(|id| seen.insert(id.clone())).collect())
    }

    fn put(&mut self, id: &str, row: Row) {
        if !self.lists.lists.contains_key(self.ask.list) {
            let head = self.lists.new_head(self.ask.label, self.ask.room);
            self.lists.set_head(&mut self.edit, self.ask.list, Some(head));
        }
        self.lists.set(&mut self.edit, self.ask.list, id, Some(row));
    }

    fn drop_row(&mut self, id: &str) {
        self.lists.set(&mut self.edit, self.ask.list, id, None);
    }

    /// The siblings under `parent`, pinned or not, as they read.
    fn level(&self, parent: Option<&str>, pinned: bool) -> Vec<String> {
        let at: HashMap<&str, usize> = self.present.iter().enumerate().map(|(n, key)| (key.as_str(), n)).collect();
        let mut out: Vec<Rank> = self.rows().into_iter().flatten()
            .filter(|(_, row)| row.parent.as_deref() == parent && row.pinned == pinned)
            .map(|(id, row)| rank(row, id, &at)).collect();
        if parent.is_none() && !pinned {
            out.extend(self.without_a_row().into_iter().map(|(n, id, _)| (true, true, "", n, id)));
        }
        out.sort();
        out.into_iter().map(|(.., id)| id).collect()
    }

    fn children(&self, id: &str) -> [(bool, Vec<String>); 2] {
        [true, false].map(|pinned| (pinned, self.level(Some(id), pinned)))
    }

    /// The rows that `id` is inside, nearest first.
    fn above(&self, id: &str) -> Vec<String> {
        let mut out = Vec::new();
        let mut at = self.row(id).parent;
        while let Some(parent) = at {
            at = self.lists.row(self.ask.list, &parent).and_then(|row| row.parent.clone());
            out.push(parent);
        }
        out
    }

    /// What is inside something else of these goes along with it.
    fn topmost(&self, ids: Vec<String>) -> Vec<String> {
        let all: HashSet<&String> = ids.iter().collect();
        ids.iter().filter(|id| !self.above(id).iter().any(|above| all.contains(above))).cloned().collect()
    }

    /// Puts `moved`, in that order, under `parent` at `at` among the others there. Those above it that had no place get
    /// one, so that they stay above it.
    fn place(&mut self, moved: &[String], parent: Option<&str>, pinned: bool, at: usize) {
        let moving: HashSet<&String> = moved.iter().collect();
        let rest: Vec<String> = self.level(parent, pinned).into_iter().filter(|id| !moving.contains(id)).collect();
        let at = at.min(rest.len());
        let order_of = |id: &String| self.lists.row(self.ask.list, id).and_then(|row| row.order.clone());
        let low = rest[..at].iter().rev().find_map(order_of);
        let high = rest[at..].iter().find_map(order_of);
        let unplaced: Vec<String> = rest[..at].iter().filter(|id| order_of(id).is_none()).cloned().collect();
        let mut ids = [unplaced, moved.to_vec()].concat();
        let keys = order::many(low.as_deref(), high.as_deref(), ids.len()).unwrap_or_else(|| {
            // Two siblings have the same order (an old step came back): number them all again.
            ids = [rest[..at].to_vec(), moved.to_vec(), rest[at..].to_vec()].concat();
            order::many(None, None, ids.len()).unwrap_or_default()
        });
        let new: HashMap<String, String> = self.without_a_row().into_iter().map(|(_, id, key)| (id, key.clone())).collect();
        let rows: Vec<(String, Row)> = ids.into_iter().zip(keys).map(|(id, key)| {
            let mut row = self.lists.row(self.ask.list, &id).cloned().unwrap_or_else(|| Row { key: new.get(&id).cloned(), ..Row::default() });
            row.order = Some(key);
            if moving.contains(&id) {
                (row.parent, row.pinned) = (parent.map(String::from), pinned);
            }
            (id, row)
        }).collect();
        for (id, row) in rows {
            self.put(&id, row);
        }
    }

    /// Gives it the place it has now, so that something can be put inside it.
    fn ensure_placed(&mut self, id: &str) {
        let row = self.row(id);
        if row.order.is_none() {
            let at = self.level(None, row.pinned).iter().position(|other| other == id).unwrap_or(usize::MAX);
            self.place(&[id.to_string()], None, row.pinned, at);
        }
    }

    /// Moves rows. A moved row lands where it was put: next to a pinned row it is pinned, anywhere else it is not.
    fn move_to(&mut self, ids: Vec<String>, spot: &Spot, give_a_place: bool) -> Result<(), String> {
        let moved = self.topmost(ids);
        if moved.is_empty() {
            return Ok(());
        }
        let (parent, pinned) = match spot {
            Spot::Before(anchor) | Spot::After(anchor) => {
                if moved.contains(anchor) {
                    return if moved.len() == 1 { Ok(()) } else { Err("Choose a place outside what you are moving.".into()) };
                }
                let row = self.row(anchor);
                (row.parent, row.pinned)
            }
            Spot::Into(target) => (target.clone(), false),
        };
        if let Some(parent) = &parent {
            let target = self.row(parent);
            if target.also || (target.key.is_some() && moved.iter().any(|id| self.row(id).also)) {
                return Err("An extra place has to be inside a group.".into());
            }
            let above = self.above(parent);
            if moved.iter().any(|id| id == parent || above.contains(id)) {
                return Err("A group can't go inside itself.".into());
            }
            self.ensure_placed(parent);
        }
        let now = self.level(parent.as_deref(), pinned);
        let moving: HashSet<&String> = moved.iter().collect();
        let rest: Vec<&String> = now.iter().filter(|id| !moving.contains(id)).collect();
        let index = |anchor: &String| rest.iter().position(|id| *id == anchor).unwrap_or(rest.len());
        let at = match spot {
            Spot::Before(anchor) => index(anchor),
            Spot::After(anchor) => index(anchor) + 1,
            // At the top level what is new goes after the placed ones, and nobody else needs a place for that.
            Spot::Into(None) => rest.iter().filter(|id| self.lists.row(self.ask.list, id).is_some_and(|row| row.order.is_some())).count(),
            Spot::Into(Some(_)) => rest.len(),
        };
        let at = at.min(rest.len());
        let wanted: Vec<&String> = rest[..at].iter().copied().chain(&moved).chain(rest[at..].iter().copied()).collect();
        let stays = wanted.iter().copied().eq(now.iter()) && moved.iter().all(|id| {
            let row = self.row(id);
            row.parent == parent && row.pinned == pinned && (row.order.is_some() || !give_a_place)
        });
        if !stays {
            self.place(&moved, parent.as_deref(), pinned, at);
        }
        Ok(())
    }

    /// What is inside moves up to its place. The row itself goes when `remove`, or when it is only a group.
    fn lift(&mut self, id: &str, remove: bool) {
        let row = self.row(id);
        let inside: Vec<String> = self.children(id).into_iter().flat_map(|(_, ids)| ids).collect();
        if !inside.is_empty() {
            self.ensure_placed(id);
            let at = self.level(row.parent.as_deref(), row.pinned).iter().position(|other| other == id).map_or(usize::MAX, |at| at + 1);
            self.place(&inside, row.parent.as_deref(), row.pinned, at);
        }
        if remove || row.key.is_none() {
            self.drop_row(id);
        }
    }

    /// The row `id` now stands for `key`.
    fn becomes(&mut self, id: &str, key: String) {
        let Some(row) = self.lists.row(self.ask.list, id).cloned() else { return };
        if row.also {
            return self.put(id, Row { key: Some(key), ..row });
        }
        let other = self.rows().into_iter().flatten().find(|(other, row)| *other != id && !row.also && row.key.as_ref() == Some(&key)).map(|(other, _)| other.clone());
        let Some(other) = other else {
            self.put(id, Row { key: Some(key), ..row });
            return;
        };
        // The one that was placed stays; when both were, the one that already had the key.
        let keep_old = self.row(&other).order.is_none() && row.order.is_some();
        let (keep, gone) = if keep_old { (id.to_string(), other) } else { (other, id.to_string()) };
        let lost = self.row(&gone);
        if self.above(&keep).contains(&gone) {
            let row = self.row(&keep);
            self.put(&keep, Row { parent: lost.parent.clone(), order: lost.order.clone(), ..row });
        }
        for (pinned, inside) in self.children(&gone) {
            if !inside.is_empty() {
                self.ensure_placed(&keep);
                self.place(&inside, Some(&keep), pinned, usize::MAX);
            }
        }
        let mut row = self.row(&keep);
        row.key = Some(key);
        lost.texts.into_iter().for_each(|(field, text)| drop(row.texts.entry(field).or_insert(text)));
        row.pinned |= lost.pinned;
        row.folded |= lost.folded;
        self.put(&keep, row);
        self.drop_row(&gone);
    }

    /// "3 AIs", "“Research”".
    fn counted(&self, ids: &[String]) -> String {
        if let [id] = ids {
            if let Some(name) = self.row(id).name() {
                return format!("“{name}”");
            }
        }
        let mut kinds: HashSet<String> = ids.iter().map(|id| self.row(id).key.map_or("group".into(), |key| key.split(':').next().unwrap_or("").to_string())).collect();
        let kind = if kinds.len() == 1 { kinds.drain().next().unwrap_or_default() } else { String::new() };
        let noun = match kind.as_str() {
            "ai" => "AI",
            "friend" => "friend",
            "moment" => "moment",
            "group" => "group",
            _ => "thing",
        };
        format!("{} {noun}{}", ids.len(), if ids.len() == 1 { "" } else { "s" })
    }

    fn spot(&self, args: &Value) -> Result<Option<Spot>, String> {
        if let Some(anchor) = args["before"].as_str() {
            return Ok(Some(Spot::Before(self.find(anchor)?)));
        }
        if let Some(anchor) = args["after"].as_str() {
            return Ok(Some(Spot::After(self.find(anchor)?)));
        }
        match args.get("into") {
            Some(into) => Ok(Some(Spot::Into(into.as_str().filter(|into| !into.is_empty()).map(|into| self.find(into)).transpose()?))),
            None => Ok(None),
        }
    }

    fn new_id(&self) -> String {
        let stamp = now().as_nanos() / 1000;
        (0..).map(|n| format!("g{stamp:x}-{n}")).find(|id| self.lists.row(self.ask.list, id).is_none()).unwrap_or_default()
    }

    /// The list as it reads with what this step did so far.
    pub fn show(&self) -> Vec<Value> {
        self.lists.show(self.ask.list, self.ask.present, self.ask.same)
    }

    /// Marks a row created in this step so undoing the step leaves it in place when anything is still inside it.
    pub fn keep_if_nonempty(&mut self, id: &str) {
        self.edit.keep_if_nonempty.insert((self.ask.list.to_string(), id.to_string()));
    }

    /// Who came by itself goes first into `group`, unless somebody gave it a place already, also one outside every group.
    /// Returns whether it was placed.
    pub fn arrive(&mut self, key: &str, group: &str) -> Result<bool, String> {
        let id = self.find(key)?;
        let row = self.row(&id);
        let is_also_somewhere = row.key.is_some() && self.rows().into_iter().flatten().any(|(_, other)| other.also && other.key == row.key);
        if row.order.is_none() && !row.pinned && !is_also_somewhere && self.lists.row(self.ask.list, group).is_some_and(|row| row.key.is_none()) {
            self.place(&[id], Some(group), false, 0);
            return Ok(true);
        }
        Ok(false)
    }

    /// Runs a verb of `change`. Gives the sentence without who, and the ids of what was added.
    pub fn run(&mut self, verb: &str, args: &Value) -> Result<(String, Vec<String>), String> {
        let done = self.apply(verb, args)?;
        self.lists.settle(&mut self.edit, self.ask.list);
        Ok(done)
    }

    fn apply(&mut self, verb: &str, args: &Value) -> Result<(String, Vec<String>), String> {
        if verb == "add" {
            return self.add(args);
        }
        if verb == "group" {
            return self.group(args);
        }
        if args.get("rows").is_none() && args.get("row").is_none() {
            return Ok((self.change_list(verb, args)?, Vec::new()));
        }
        let ids = self.found(args)?;
        if ids.is_empty() {
            return Err("Say which rows.".into());
        }
        let what = self.counted(&ids);
        let says = match verb {
            "also" => {
                let Some(Spot::Into(Some(group))) = self.spot(args)? else { return Err("Choose a group.".into()) };
                let target = self.row(&group);
                if target.key.is_some() { return Err("Choose a group.".into()) }
                let mut made = Vec::new();
                let mut here: HashSet<_> = self.rows().into_iter().flatten().filter(|(_, row)| row.parent.as_ref() == Some(&group))
                    .filter_map(|(_, row)| row.key.clone()).collect();
                for id in ids {
                    let key = self.row(&id).key.ok_or("A group can only be in one place.")?;
                    if here.insert(key) {
                        made.push(self.extra(&id)?);
                    }
                }
                self.move_to(made.clone(), &Spot::Into(Some(group)), true)?;
                let name = target.name().map_or("a group".into(), |name| format!("“{name}”"));
                return Ok((format!("put {what} also into {name}"), made));
            }
            "move" => {
                let spot = self.spot(args)?.ok_or("Say where: before, after or into.")?;
                let into = match &spot {
                    Spot::Into(Some(target)) => format!(" into {}", self.row(target).name().map_or("a group".into(), |name| format!("“{name}”"))),
                    Spot::Into(None) => " to the top level".into(),
                    _ => String::new(),
                };
                self.move_to(ids, &spot, false)?;
                format!("moved {what}{into}")
            }
            _ if YES_OR_NO.iter().chain(&TEXTS).any(|(known, _)| *known == verb) => {
                let field = YES_OR_NO.iter().find(|(known, _)| *known == verb).map(|(_, field)| *field);
                let value = if field.is_some() { None } else { text(args, verb)? };
                let yes = field.is_some_and(|field| args[field].as_bool().unwrap_or(true));
                if verb == "close" && ids.iter().any(|id| self.row(id).key.is_some()) {
                    return Err("Choose a group.".into());
                }
                for id in &ids {
                    let mut row = self.row(id);
                    match verb {
                        "fold" => row.folded = yes,
                        "pin" => row.pinned = yes,
                        "close" => row.closed = yes,
                        _ => row.say(&json!({ verb: value.clone().unwrap_or_default() }))?,
                    }
                    if row.key.is_some() && row.plain() && !self.rows().into_iter().flatten().any(|(_, other)| other.also && other.key == row.key) {
                        self.drop_row(id);
                    } else if self.lists.row(self.ask.list, id) != Some(&row) {
                        self.put(id, row);
                    }
                }
                match verb {
                    "name" => match value {
                        None => format!("took the name off {what}"),
                        Some(name) if what.starts_with('“') => format!("renamed {what} to “{name}”"),
                        Some(name) => format!("named {what} “{name}”"),
                    },
                    "colour" => format!("coloured {what}"),
                    "says" => format!("said what {what} is for"),
                    "fold" => format!("{} {what}", if yes { "folded" } else { "opened" }),
                    "pin" => format!("{} {what}", if yes { "pinned" } else { "unpinned" }),
                    "close" => format!("{} {what} to newcomers", if yes { "closed" } else { "opened" }),
                    _ => format!("changed the {verb} of {what}"),
                }
            }
            "ungroup" => {
                for id in &ids {
                    self.lift(id, false);
                }
                format!("took {what} apart")
            }
            "remove" => {
                for id in &ids {
                    self.lift(id, true);
                }
                format!("removed {what}")
            }
            _ => return Err(format!("There is no “{verb}” for lists.")),
        };
        Ok((says, Vec::new()))
    }

    fn add(&mut self, args: &Value) -> Result<(String, Vec<String>), String> {
        let items = match &args["rows"] {
            Value::Array(items) => items.clone(),
            _ if ["key", "row", "name"].iter().any(|field| args[*field].is_string()) => vec![args.clone()],
            _ => return Ok((self.change_list("add", args)?, Vec::new())),
        };
        let mut ids = Vec::new();
        for item in &items {
            let key = item.as_str().or_else(|| item["key"].as_str()).or_else(|| item["row"].as_str()).map(|key| (self.ask.same)(key).unwrap_or_else(|| key.to_string()));
            // Never twice: what is there already is that row.
            let id = match &key {
                Some(key) => {
                    let none = HashMap::new();
                    let rows = self.rows().unwrap_or(&none);
                    rows.iter().find(|(_, row)| !row.also && row.key.as_ref() == Some(key)).map_or_else(|| free_id(rows, key), |(id, _)| id.clone())
                }
                None => self.new_id(),
            };
            let mut row = self.row(&id);
            row.key = row.key.or(key);
            row.say(item)?;
            if self.lists.row(self.ask.list, &id) != Some(&row) {
                self.put(&id, row);
            }
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
        if ids.is_empty() {
            return Err("Say what to add.".into());
        }
        match self.spot(args)? {
            Some(spot) => self.move_to(ids.clone(), &spot, true)?,
            None => {
                let new: Vec<String> = ids.iter().filter(|id| self.row(id).order.is_none()).cloned().collect();
                self.move_to(new, &Spot::Into(None), true)?;
            }
        }
        Ok((format!("added {}", self.counted(&ids)), ids))
    }

    fn extra(&mut self, id: &str) -> Result<String, String> {
        let row = self.row(id);
        let key = row.key.clone().ok_or("A group can only be in one place.")?;
        // A previously unplaced key still needs its own row, even when it goes away.
        if self.lists.row(self.ask.list, id).is_none() { self.put(id, row); }
        let extra = free_id(self.rows().unwrap(), &format!("also:{key}"));
        self.put(&extra, Row { key: Some(key), also: true, ..Row::default() });
        Ok(extra)
    }

    /// `rows` with a `name` make one group; `groups` makes several in one step.
    fn group(&mut self, args: &Value) -> Result<(String, Vec<String>), String> {
        let specs = match &args["groups"] {
            Value::Array(specs) => specs.clone(),
            _ => vec![args.clone()],
        };
        let mut made = Vec::new();
        let mut taken = Vec::new();
        let mut names = Vec::new();
        for spec in &specs {
            let mut ids = self.topmost(self.found(spec)?);
            let Some(first) = ids.first() else { return Err("Say which rows to group.".into()) };
            // If the first one was already grouped, put the next group beside that one.
            let anchor = if taken.contains(first) { made.last().cloned().unwrap_or_default() } else { first.clone() };
            let row = self.row(&anchor);
            let at = self.level(row.parent.as_deref(), row.pinned).iter().position(|id| id == &anchor).unwrap_or(0) + usize::from(taken.contains(first));
            for id in &mut ids {
                if taken.contains(id) { *id = self.extra(id)?; } else { taken.push(id.clone()); }
            }
            let group = self.new_id();
            let mut new = Row { parent: row.parent.clone(), pinned: row.pinned, folded: spec["folded"] == true, ..Row::default() };
            new.say(spec)?;
            names.push(new.name().cloned());
            self.put(&group, new);
            self.place(std::slice::from_ref(&group), row.parent.as_deref(), row.pinned, at);
            self.place(&ids, Some(&group), false, 0);
            made.push(group);
        }
        let what = self.counted(&taken);
        let says = match (&names[..], made.len()) {
            ([Some(name)], _) => format!("put {what} into “{name}”"),
            (_, 1) => format!("put {what} into a group"),
            (_, groups) => format!("put {what} into {groups} groups"),
        };
        Ok((says, made))
    }

    /// The list itself: its label, colour, icon, place among the lists, or all of it.
    fn change_list(&mut self, verb: &str, args: &Value) -> Result<String, String> {
        let there = self.lists.lists.get(self.ask.list).map(|list| list.head.clone());
        if there.is_none() && matches!(verb, "move" | "remove") {
            return Ok(String::new());
        }
        let mut head = there.clone().unwrap_or_else(|| self.lists.new_head(self.ask.label, self.ask.room));
        let label = head.label.clone();
        let says = match verb {
            "add" => {
                head.label = text(args, "label")?.unwrap_or(head.label);
                head.colour = text(args, "colour")?.or(head.colour);
                head.icon = text(args, "icon")?.or(head.icon);
                format!("made the list “{}”", head.label)
            }
            "name" => {
                head.label = text(args, "name")?.ok_or("A list needs a name.")?;
                format!("named the list “{}”", head.label)
            }
            "colour" => {
                head.colour = text(args, "colour")?;
                format!("coloured the list “{label}”")
            }
            "icon" => {
                head.icon = text(args, "icon")?;
                format!("changed the icon of the list “{label}”")
            }
            "move" => {
                let (anchor, after) = match (args["before"].as_str(), args["after"].as_str()) {
                    (Some(anchor), _) => (anchor, false),
                    (_, Some(anchor)) => (anchor, true),
                    _ => return Err("Say where: before or after another list.".into()),
                };
                let others: Vec<(String, Option<String>)> = {
                    let mut all: Vec<_> = self.lists.lists.iter().filter(|(id, _)| id.as_str() != self.ask.list).map(|(id, list)| (list.head.order.clone(), id.clone())).collect();
                    all.sort();
                    all.into_iter().map(|(order, id)| (id, order)).collect()
                };
                let at = others.iter().position(|(id, _)| id == anchor).ok_or_else(|| format!("There is no list “{anchor}”."))? + usize::from(after);
                let low = at.checked_sub(1).and_then(|n| others[n].1.as_deref());
                head.order = order::between(low, others.get(at).and_then(|other| other.1.as_deref())).or(head.order);
                format!("moved the list “{label}”")
            }
            "remove" => {
                let ids: Vec<String> = self.rows().into_iter().flat_map(|rows| rows.keys().cloned()).collect();
                for id in ids {
                    self.drop_row(&id);
                }
                self.lists.set_head(&mut self.edit, self.ask.list, None);
                return Ok(format!("removed the list “{label}”"));
            }
            "ungroup" | "fold" | "pin" => return Err("Say which rows.".into()),
            _ => return Err(format!("There is no “{verb}” for lists.")),
        };
        if there.as_ref() != Some(&head) {
            self.lists.set_head(&mut self.edit, self.ask.list, Some(head));
        }
        Ok(says)
    }
}
