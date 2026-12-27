//! The rows of `read-data`, as tables. Every number and word comes from here.

use std::collections::BTreeMap;

use indexmap::IndexMap;
use serde_json::{Map, Value};

pub type Row = Map<String, Value>;

/// The rows of one table, in the order they are written: people see groups and choices in it. The fields of a row are sorted
/// instead, so two rows that say the same are the same, whoever wrote them and wherever they were kept.
pub type Table = IndexMap<String, Value>;

/// What every part calls the person at this computer. Nobody else can have this name.
pub const ME: &str = "me";

#[derive(Clone, Default)]
pub struct Data {
    tables: BTreeMap<String, Table>,
}

impl Data {
    /// Adds rows to the tables. Called again, it adds more: a person's own pictures, sounds and moments.
    pub fn add(&mut self, data: &Value) {
        for (name, rows) in data.as_object().into_iter().flatten() {
            let rows = rows.get("rows").unwrap_or(rows).as_object().into_iter().flatten();
            self.table_mut(name).extend(rows.map(|(id, row)| (id.clone(), row.clone())));
        }
    }

    /// Whole tables, such as `data.json`, in their own order. Once they are a `Value`, their rows are sorted by name.
    pub fn add_tables(&mut self, tables: BTreeMap<String, Table>) {
        tables.into_iter().for_each(|(name, rows)| self.table_mut(&name).extend(rows));
    }

    pub(crate) fn remove(&mut self, table: &str, id: &str) {
        self.table_mut(table).shift_remove(id);
    }

    fn table_mut(&mut self, name: &str) -> &mut Table {
        self.tables.entry(name.to_string()).or_default()
    }

    /// The fields of a row the way the table that knows them lists them, so the same settings are always said in the same order,
    /// whoever wrote them. `with.` finds `with.size` in `limits`. What nobody knows comes last.
    pub fn in_order<'r>(&self, table: &str, front: &str, fields: Option<&'r Value>) -> Vec<(&'r String, &'r Value)> {
        let place = |name: &str| self.table(table).and_then(|rows| rows.get_index_of(&format!("{front}{name}"))).unwrap_or(usize::MAX);
        let mut fields: Vec<_> = fields.and_then(Value::as_object).into_iter().flatten().collect();
        fields.sort_by_cached_key(|(name, _)| place(name));
        fields
    }

    pub fn is_empty(&self) -> bool {
        self.tables.is_empty()
    }

    pub fn table(&self, name: &str) -> Option<&Table> {
        self.tables.get(name)
    }

    pub fn row(&self, table: &str, id: &str) -> Option<&Value> {
        self.table(table)?.get(id)
    }

    /// The table that holds the words of a kind: a `material` is a row of `materials`.
    pub fn table_of(&self, kind: &str) -> Option<&Table> {
        self.table(&format!("{kind}s"))
    }

    pub fn row_of(&self, kind: &str, id: &str) -> Option<&Value> {
        self.table_of(kind)?.get(id)
    }

    pub fn limit(&self, name: &str) -> &Value {
        self.row("limits", name).unwrap_or(&Value::Null)
    }

    pub fn start(&self, name: &str) -> &Value {
        &self.limit(name)["start"]
    }

    /// The least and the most of a limit. A limit that is one number is the most.
    pub fn range(&self, name: &str) -> (f64, f64) {
        range(self.limit(name))
    }

    pub fn most(&self, name: &str) -> f64 {
        self.range(name).1
    }

    pub fn list(&self, name: &str) -> Vec<&str> {
        choices(self.limit(name))
    }

    pub fn is_one_of(&self, name: &str, word: &str) -> bool {
        self.list(name).contains(&word)
    }

    /// How `Juno, Pax and 18 more` is said in the person's language.
    pub fn word<'a>(&'a self, name: &'a str) -> &'a str {
        self.row("words", name).and_then(Value::as_str).unwrap_or(name)
    }
}

/// Least and most of a rule, however it is written: `value` in `limits.json`, `least` and `most` everywhere else.
pub fn range(rule: &Value) -> (f64, f64) {
    let end = |at: usize, name: &str| rule["value"][at].as_f64().or(rule[name].as_f64());
    let one = rule["value"].as_f64();
    (end(0, "least").unwrap_or(0.0), one.or(end(1, "most")).unwrap_or(f64::MAX))
}

pub fn choices(rule: &Value) -> Vec<&str> {
    let list = rule["value"].as_array().or(rule["choices"].as_array());
    list.into_iter().flatten().filter_map(Value::as_str).collect()
}

/// The rows every test plays with.
#[cfg(test)]
pub(crate) mod tests {
    use std::sync::LazyLock;

    use super::*;

    pub const ROWS: &str = include_str!("../../../built-stored-bytes/data.json");

    /// The rows as every app gets them. Read once for all the tests: it is most of what one costs.
    pub fn built() -> Data {
        static READ: LazyLock<Data> = LazyLock::new(|| {
            let mut data = Data::default();
            data.add_tables(serde_json::from_str(ROWS).unwrap());
            data
        });
        READ.clone()
    }

    /// The rows as `read-data` has them right now, without the packs.
    pub fn written() -> Data {
        #[derive(serde::Deserialize)]
        struct File {
            rows: Table,
        }
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../read-data");
        let mut data = Data::default();
        for folder in [folder.clone(), folder.join("pieces")] {
            for path in std::fs::read_dir(folder).unwrap().flatten().map(|file| file.path()).filter(|path| path.extension().is_some_and(|end| end == "json")) {
                let file: File = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap_or_else(|why| panic!("{}: {why}", path.display()));
                data.add_tables([(path.file_stem().unwrap().to_string_lossy().into_owned(), file.rows)].into());
            }
        }
        data
    }

    #[test]
    fn a_table_keeps_the_order_it_is_written_in_and_the_fields_of_a_row_are_sorted() {
        let mut data = Data::default();
        data.add_tables(serde_json::from_str(r#"{"days": {"monday": {"words": "Monday", "short": "Mo"}, "friday": {}, "any": {}}}"#).unwrap());
        data.add(&serde_json::json!({"days": {"friday": {"words": "Friday"}, "always": {}}}));
        let days: Vec<&str> = data.table("days").unwrap().keys().map(String::as_str).collect();
        assert_eq!(days, ["monday", "friday", "any", "always"], "a row that changes stays where it is, a new one comes last");
        assert_eq!(data.row("days", "monday").unwrap().to_string(), r#"{"short":"Mo","words":"Monday"}"#, "a library around us switched on “preserve_order” of serde_json: what the program hashes as JSON changes with it");
        assert_eq!(data.row("days", "friday").unwrap()["words"], "Friday");
    }
}
