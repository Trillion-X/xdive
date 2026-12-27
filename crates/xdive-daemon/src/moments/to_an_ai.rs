//! What an AI hears back: words, and the row it may change. The app gets the same answers as data.

use crate::by_hand::program;
use serde_json::{json, Value};

/// `name`: what the AI that asked is called here.
pub fn in_words(op: &str, answer: Value, name: &str) -> Value {
    let words = match op {
        _ if answer["letter"].is_string() => text(&answer["letter"]).to_string(),
        "moments_find" => found(&answer),
        "moments_play" | "moments_tell" => match (answer["words"].as_str(), answer["answer"].as_str()) {
            (Some(words), _) => words.to_string(),
            (None, Some("play" | "smaller")) => "It plays now.".to_string(),
            _ => "It doesn’t play now.".to_string(),
        },
        "moments_stop" => format!("Stopped {}.", answer["stopped"]),
        "moments_clip" => format!(
            "Kept as “{}”, with id {}. To keep a part of it, do \"change\" with that id and put: {{\"at\": \"do.0.with.cut\", \"value\": [from, to]}} in milliseconds, with to null for its end. Only the person sends, saves or shares it.\n{}",
            text(&answer["row"]["name"]), text(&answer["id"]), answer["row"]
        ),
        "moments_send" => text(&answer["words"]).to_string(),
        "moments_people" => match all(&answer["people"]).map(|one| text(&one["name"])).collect::<Vec<_>>().join(", ") {
            nobody if nobody.is_empty() => "No friend is in the room now.".to_string(),
            names => format!("In the room now: {names}."),
        },
        "moments_forget" if answer["undo"] == true => format!("{} is out of sight. The same with undo: true brings it back.", text(&answer["name"])),
        _ if answer["gone"] == true => "That was its first step, so it is gone.".to_string(),
        _ => one(&answer, name),
    };
    json!({ "ok": true, "words": words })
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

fn all(list: &Value) -> impl Iterator<Item = &Value> {
    list.as_array().into_iter().flatten()
}

fn found(answer: &Value) -> String {
    let lines = all(&answer["groups"]).flat_map(|group| all(&group["items"])).map(|item| match item["value"].as_str() {
        Some(value) => format!("{value}: {}", text(&item["name"])),
        None => format!("{}: {}{}", text(&item["id"]), text(&item["words"]), if item["on"] == true { " (on)" } else { "" }),
    });
    let mut lines: Vec<String> = lines.collect();
    let more = answer["found"].as_u64().unwrap_or_default().saturating_sub(lines.len() as u64);
    // Looked for by its words, the best come first, so what is left out fits worse.
    let looked = answer["groups"][0]["id"] == "found";
    let end = match (lines.is_empty(), looked) {
        (true, true) => Some("Nothing here is that yet. Make it: call moments_make with their wish as `words`.".to_string()),
        (true, false) => Some("Nothing found.".to_string()),
        (false, true) => Some("When none of these is what they want, make it: call moments_make with their wish as `words`.".to_string()),
        (false, false) => (more > 0).then(|| format!("{more} more. Say words to look for.")),
    };
    lines.extend(end);
    lines.join("\n")
}

/// What nothing on this computer sees has to come from whoever does. One line for each such event the moment waits for.
fn to_tell(row: &Value) -> String {
    let listens = all(&row["while"]).flat_map(|listens| all(&listens["when"]));
    let mut words: Vec<&str> = Vec::new();
    for on in all(&row["when"]).chain(listens).chain(all(&row["ends"])).filter_map(|trigger| trigger["on"].as_str()) {
        if !words.contains(&on) && super::known().row("events", on).is_none_or(|event| event["told"] == true) {
            words.push(on);
        }
    }
    let lines = words.into_iter().map(|on| {
        let event = super::known().row("events", on);
        let mut said = vec![("on", json!(on))];
        // What is made of another fact comes by itself.
        let usual = event.and_then(|event| event["try"].as_object()).into_iter().flatten();
        said.extend(usual.filter(|(fact, _)| event.is_some_and(|event| event["facts"][fact.as_str()]["of"].is_null())).map(|(fact, value)| (fact.as_str(), value.clone())));
        said.push(("id", json!("17")));
        let said: Vec<String> = said.into_iter().map(|(fact, value)| format!("{}:{value}", json!(fact))).collect();
        let command = format!(r#"{{"do":"tell","event":{{{}}}}}"#, said.join(",")).replace('\'', r"'\''");
        format!("- {}: {} moments '{command}'", event.map_or(on, |event| text(&event["words"])), program())
    });
    let lines: Vec<String> = lines.collect();
    if lines.is_empty() {
        return String::new();
    }
    format!("xDive can’t see this happen, so whoever sees it says so with this command. Put it where it happens, such as in the shop’s webhook or a script, with the real facts. The same id counts once.\n{}\n", lines.join("\n"))
}

fn one(answer: &Value, name: &str) -> String {
    let row = &answer["row"];
    let is_on = match (answer["on"] == true, answer["instead_of"].as_str()) {
        (true, _) => "It is on.".to_string(),
        (_, None) => "It is off until the person switches it on in xDive’s menu. Tell them its name.".to_string(),
        (_, Some(before)) => format!("It is a changed copy of {before}, which stays as it is until the person switches this one on in xDive’s menu. Then it takes that one’s place. You are done: tell them so."),
    };
    let by = if row["from"]["by"] == name { format!("Made by {name}, which is your name here.\n") } else { String::new() };
    let mut words = format!("{} (id {}): {}\n{is_on}\n{by}", text(&row["name"]), text(&answer["id"]), text(&answer["sentence"]["words"]));
    let problems: Vec<String> = all(&answer["problems"]).map(|problem| format!("- {}: {}", text(&problem["at"]), text(&problem["words"]))).collect();
    if !problems.is_empty() {
        words += &format!("What is wrong with it, so mend it:\n{}\n", problems.join("\n"));
    }
    words += &to_tell(row);
    format!("{words}The whole moment:\n{row}")
}
