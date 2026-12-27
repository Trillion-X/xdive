//! User-editable direct commands. Match a whole utterance before looking
//! up names. Never apply templates to a tool's explanation or a quotation.
use crate::state::{DaemonError, DaemonState};
use serde_json::{json, Map, Value};

fn strings(v: &Value) -> impl Iterator<Item = &str> {
    v.as_array().into_iter().flatten().filter_map(Value::as_str)
}
fn words(text: &str) -> String {
    text.trim()
        .trim_end_matches(['.', '!', '?'])
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

pub(crate) fn parse(rules: &Value, text: &str) -> Option<Value> {
    let line = words(text);
    if line.contains(['"', '“', '”', '\n']) {
        return None;
    }
    for row in rules["commands"].as_array()? {
        let (action, form) = (row[0].as_str()?, row[1].as_str()?);
        let Some((start, end)) = form.split_once("{who}") else {
            if line == form {
                return Some(json!({"action":action}));
            }
            continue;
        };
        let Some(body) = line.strip_prefix(start).and_then(|s| s.strip_suffix(end)) else {
            continue;
        };
        let (who, topic) = rules["about"]
            .as_str()
            .and_then(|sep| body.split_once(sep))
            .unwrap_or((body, ""));
        let mut names = who.to_string();
        if action == "group" {
            for sep in strings(&rules["separators"]).filter(|s| !s.is_empty()) {
                names = names.replace(sep, "\n");
            }
        }
        let names: Vec<_> = names
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect();
        return Some(json!({"action":action,"names":names,"topic":topic}));
    }
    None
}

fn field<'a>(actor: &'a Value, key: &str) -> &'a str {
    actor[key].as_str().unwrap_or("")
}
fn known(actor: &Value, id: &str) -> bool {
    ["id", "canonical_key", "client"]
        .iter()
        .any(|k| actor[*k] == id)
        || strings(&actor["connections"]).any(|s| s == id)
}
pub(crate) fn resolve(
    rules: &Value,
    rows: &[Value],
    list: &[Value],
    query: &str,
    topic: &str,
    group: bool,
) -> Result<Vec<String>, DaemonError> {
    let wanted = words(query);
    let subject = wanted
        .split_whitespace()
        .filter(|w| !strings(&rules["ignore"]).any(|i| i == *w))
        .collect::<Vec<_>>()
        .join(" ");
    let ambiguous = || DaemonError::BadRequest("More than one match. Choose a chat.".into());
    let missing =
        || DaemonError::BadRequest("Nobody matched. Choose a chat to leave a message.".into());
    if subject.is_empty() {
        return Err(missing());
    }
    let teams: Vec<_> = list
        .iter()
        .filter(|r| r["key"].is_null() && words(field(r, "name")) == subject)
        .collect();
    if teams.len() > 1 {
        return Err(ambiguous());
    }
    let mut team: Vec<_> = strings(&rules["teams"][&subject]).collect();
    if let Some(t) = teams.first() {
        team.extend(
            list.iter()
                .filter(|r| r["parent"] == t["id"])
                .filter_map(|r| r["actor"].as_str()),
        );
    }
    let named: Vec<_> = rows
        .iter()
        .filter(|r| words(field(r, "name")) == wanted || known(r, query))
        .collect();
    if named.len() > 1 || (!named.is_empty() && !team.is_empty()) {
        return Err(ambiguous());
    }
    if let Some(row) = named.first() {
        return Ok(vec![field(row, "id").into()]);
    }
    if !team.is_empty() {
        let mut candidates: Vec<_> = team
            .iter()
            .filter_map(|id| rows.iter().find(|r| known(r, id)))
            .collect();
        if candidates.is_empty() {
            return Err(missing());
        }
        candidates.sort_by_key(|r| {
            let doing = words(field(r, "working_on"));
            strings(&rules["team_order"])
                .map(|key| match key {
                    "free" => i32::from(
                        r["busy"] == true || r["status"] == "working" || r["state"] == "working",
                    ),
                    "topic" => {
                        -(topic
                            .split_whitespace()
                            .filter(|w| doing.split_whitespace().any(|word| word == *w))
                            .count() as i32)
                    }
                    _ => 0,
                })
                .collect::<Vec<_>>()
        });
        let online = |row: &&Value| row["present"] != 0 || row["held"] == true;
        if candidates.iter().any(online) {
            candidates.retain(online);
        }
        if !group {
            candidates.truncate(1)
        }
        return Ok(candidates
            .into_iter()
            .map(|r| field(r, "id").into())
            .collect());
    }
    let mut matched = rows.iter().filter(|r| {
        strings(&rules["roles"][&subject]).any(|id| known(r, id))
            || ["ephemeral_role", "working_on"].iter().any(|k| {
                let doing = words(field(r, k));
                subject
                    .split_whitespace()
                    .all(|s| doing.split(|c: char| !c.is_alphanumeric()).any(|w| w == s))
            })
    });
    let row = matched.next().ok_or_else(missing)?;
    if matched.next().is_some() {
        return Err(ambiguous());
    }
    Ok(vec![field(row, "id").into()])
}

impl DaemonState {
    pub(crate) fn call_rules(&self) -> Value {
        let mut rules: Value = serde_json::from_str(include_str!("../read-data/calls.json"))
            .expect("shipped call rules");
        if let Some(Value::Object(overrides)) =
            std::fs::read(self.data_dir_resolved().join("calls.json"))
                .ok()
                .and_then(|data| serde_json::from_slice(&data).ok())
        {
            rules.as_object_mut().unwrap().extend(overrides);
        }
        rules
    }
    pub(crate) fn call_names(
        &self,
        req: &Map<String, Value>,
        actors: &[Value],
        rules: &Value,
    ) -> Result<Vec<String>, DaemonError> {
        let mut ids = crate::hub_ops::normalize_targeted_actor_ids(req.get("ids"))
            .map_err(DaemonError::BadRequest)?;
        if let Some(names) = req.get("names") {
            let rows = crate::lists::op(self, "lists_show", &Map::new(), None)?;
            let list = rows["rows"].as_array().map_or(&[][..], Vec::as_slice);
            let topic = req.get("topic").and_then(Value::as_str).unwrap_or("");
            for name in strings(names) {
                for id in resolve(
                    rules,
                    actors,
                    list,
                    name,
                    topic,
                    req.get("action") == Some(&json!("group")),
                )? {
                    if !ids.contains(&id) {
                        ids.push(id)
                    }
                }
            }
        }
        Ok(ids)
    }
}
