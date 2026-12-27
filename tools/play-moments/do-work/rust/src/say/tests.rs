//! Every row there is, said and tapped. `WRITE_SENTENCES=1 cargo test say::` writes `test/sentences.json` anew:
//! read it aloud before you keep it.

use std::fs;
use std::path::{Path, PathBuf};

use serde_json::{json, Map, Value};

use super::*;

fn tool() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn files(folder: &Path) -> Vec<(String, Value)> {
    let mut found: Vec<PathBuf> = fs::read_dir(folder).into_iter().flatten().flatten().map(|file| file.path()).collect();
    found.retain(|path| path.extension().is_some_and(|end| end == "json"));
    found.sort();
    found.into_iter().map(|path| {
        let name = path.file_stem().unwrap().to_string_lossy().into_owned();
        let file = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap_or_else(|why| panic!("{}: {why}", path.display()));
        (name, file)
    }).collect()
}

/// The rows of `read-data` and every moment there is: the sixteen the format was tried with, and the packs.
fn everything() -> (Data, Vec<(String, Value)>) {
    let mut data = crate::data::tests::written();
    let mut rows = Vec::new();
    for folder in ["test/rows", "read-data/packs"] {
        for (name, file) in files(&tool().join(folder)) {
            for (id, row) in file["rows"].as_object().into_iter().flatten() {
                let mut row = row.clone();
                row["id"] = json!(id);
                data.add(&json!({"moments": {id.clone(): row.clone()}}));
                rows.push((format!("{name}/{id}"), row));
            }
        }
    }
    (data, rows)
}

#[test]
fn a_wish_that_stays_inside_is_not_told_to_everybody() {
    let (data, _) = everything();
    let say = |event: &str| shown(&read(&data, &json!({"id": "one", "words": "One.", "do": [{"tell": event}]}), "en")["parts"]);
    assert!(say("clip.wanted").ends_with("say that [a clip is wanted]."), "{}", say("clip.wanted"));
    assert!(say("goal.hit").contains("tell everybody that ["), "{}", say("goal.hit"));
}

#[test]
fn what_is_set_for_one_of_them_says_whose() {
    let (data, _) = everything();
    let say = |set: Value, start: &str| shown(&read(&data, &json!({"id": "one", "words": "One.", "do": [{"set": set}], "blanks": {"one": {"label": "Who?", "kind": "person", "start": start}}}), "en")["parts"]);
    // Nothing is drawn, so nobody says where.
    assert_eq!(say(json!({"cursor.show": {"all": "none", "Juno": "all"}, "cursor.size": {"Juno": 2}}), ""), "When [I tap it], [show] Juno’s [cursor], [hide] everybody else’s [cursor] and [make] Juno’s [cursor bigger].");
    assert_eq!(say(json!({"cursor.show": {"all": "none", "{one}": "all"}}), ""), "When [I tap it], [show] [somebody’s] [cursor] and [hide] everybody else’s [cursor].");
    assert_eq!(say(json!({"cursor.show": {"{one}": "needs-me"}}), "Juno"), "When [I tap it], [show] [Juno’s] [cursor only when it needs me].");
    assert_eq!(say(json!({"cursor.things": {"group:night": false}, "cursor.family": {"me": "favorites"}}), ""), "When [I tap it], pick my character from [favorites] and [hide what] the night group’s [cursor draws].");
    assert_eq!(say(json!({"cursor.parts": ["arrow", "face"]}), ""), "When [I tap it], [show cursors as arrows with faces].");
    // What it could be instead is said of the same one.
    let said = read(&data, &json!({"id": "one", "words": "One.", "do": [{"set": {"cursor.show": {"Juno": "all"}, "cursor.things": {"Juno": true}}}]}), "en");
    let names = |at: &str| all_parts(&said).into_iter().find(|part| part["at"] == at).map(|part| part["names"].clone());
    assert_eq!(names("do.0.set.cursor.show.Juno"), Some(json!(["Show Juno’s cursor", "Show Juno’s cursor only when it needs me", "Hide Juno’s cursor"])));
    assert_eq!(names("do.0.set.cursor.things.Juno"), Some(json!(["Show what Juno’s cursor draws", "Hide what Juno’s cursor draws"])));
    // A name with a dot in it is one name.
    let row = json!({"id": "one", "words": "One.", "do": [{"set": {"cursor.show": {"Dr. Who": "all"}}}]});
    assert_eq!(put(&data, &row, "do.0.set.cursor.show.Dr. Who", &json!("none")).unwrap().row["do"][0]["set"], json!({"cursor.show": {"Dr. Who": "none"}}));
}

fn all_parts(said: &Value) -> Vec<&Value> {
    let lines = said["lines"].as_array().into_iter().flatten().flat_map(|line| line["parts"].as_array().into_iter().flatten());
    said["parts"].as_array().into_iter().flatten().chain(lines).collect()
}

/// The sentence with the words that can be tapped in [brackets].
fn shown(parts: &Value) -> String {
    let words = |part: &Value| {
        let words = part["words"].as_str().unwrap_or_default().to_string();
        if part.get("at").is_some() { format!("[{words}]") } else { words }
    };
    parts.as_array().into_iter().flatten().map(words).collect()
}

fn said_as_text(said: &Value) -> Value {
    let mut out = Map::new();
    out.insert("says".into(), json!(shown(&said["parts"])));
    if said["short"] == true {
        out.insert("lines".into(), said["lines"].as_array().into_iter().flatten().map(|line| json!(shown(&line["parts"]))).collect());
    }
    Value::Object(out)
}

#[test]
fn every_row_reads_as_written_down() {
    let (data, rows) = everything();
    let now: Map<String, Value> = rows.iter().map(|(name, row)| (name.clone(), said_as_text(&read(&data, row, "en")))).collect();
    let file = tool().join("test/sentences.json");
    if std::env::var_os("WRITE_SENTENCES").is_some() {
        let what = "What every row says. Words in [brackets] can be tapped";
        fs::write(&file, serde_json::to_string_pretty(&json!({"what": what, "rows": now})).unwrap() + "\n").unwrap();
    }
    let written: Value = serde_json::from_str(&fs::read_to_string(&file).unwrap_or_default()).unwrap_or_default();
    // The packs are directed and changed by others. Their sentences are written down to be read, not held to.
    let changed: Vec<&String> = now.iter().filter(|(name, said)| name.starts_with("sixteen/") && written["rows"].get(name.as_str()) != Some(*said)).map(|(name, _)| name).collect();
    assert!(changed.is_empty(), "These rows are said another way now: {changed:?}");
    assert!(written["rows"].as_object().is_some_and(|rows| !rows.is_empty()), "test/sentences.json is missing");
}

#[test]
fn nobody_sees_the_machine() {
    let (data, rows) = everything();
    for (name, row) in &rows {
        let said = read(&data, row, "en");
        let lines = said["lines"].as_array().into_iter().flatten().map(|line| shown(&line["parts"]));
        for text in std::iter::once(shown(&said["parts"])).chain(lines) {
            for wrong in ["{", "}", "  ", " ,", " .", "..", ",,", "[]", " a a", "_", ".play", "with.", "very [a ", "very [an ", "very [half a"] {
                assert!(!text.contains(wrong), "{name} says “{wrong}”: {text}");
            }
            assert!(!text.is_empty(), "{name} says nothing");
        }
    }
}

#[test]
fn what_is_tapped_can_be_put_back() {
    let (data, rows) = everything();
    let (mut reading, mut putting, mut puts) = (std::time::Duration::ZERO, std::time::Duration::ZERO, 0);
    for (name, row) in &rows {
        let whole = check::check(&data, row).row;
        let began = std::time::Instant::now();
        let said = read(&data, row, "en");
        reading += began.elapsed();
        let mut taps = 0;
        // Every tap of the sixteen. Of the packs, one of each sort in a row: their paths differ only in numbers.
        let mut sorts = std::collections::BTreeSet::new();
        for part in all_parts(&said).into_iter().filter(|part| part.get("at").is_some()) {
            let at = part["at"].as_str().unwrap();
            let sort: String = at.chars().filter(|c| !c.is_ascii_digit()).collect();
            if !sorts.insert((sort, part["kind"].to_string())) && !name.starts_with("sixteen/") {
                taps += 1;
                continue;
            }
            let began = std::time::Instant::now();
            let after = put(&data, row, at, &part["value"]).unwrap_or_else(|why| panic!("{name}, {at}: {why}"));
            putting += began.elapsed();
            puts += 1;
            assert_eq!(after.row, whole, "{name}: putting {} back at {at} changed the row", part["value"]);
            if part["may_go"] == true {
                assert_ne!(put(&data, row, at, &Value::Null).unwrap().row, whole, "{name}, {at}");
            }
            taps += 1;
        }
        assert!(taps > 0, "{name} has nothing to tap");
    }
    println!("{} rows, read {:?} each, {puts} puts, {:?} each", rows.len(), reading / rows.len() as u32, putting / puts);
}

/// Whatever is put anywhere, there is an answer in words and no panic.
#[test]
fn rubbish_is_answered() {
    let (data, rows) = everything();
    let odd = [json!(null), json!(""), json!("x"), json!(-1), json!(1e99), json!([]), json!({}), json!([1, 2]), json!({"on": "tap"}), json!(true), json!("‹‹›")];
    let ways = ["", ".", "do", "do.+", "do.99.play", "do.0", "do.0.with.many", "do.x", "when.5", "who.name", "while.0.do.+", "blanks.a.start", "a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p.q.r"];
    for (_, row) in rows.iter().take(6) {
        for at in ways {
            for value in &odd {
                let _ = put(&data, row, at, value);
                let _ = add(&data, row, at, value);
                let _ = read(&data, &put(&data, row, at, value).map_or_else(|_| value.clone(), |checked| checked.row), "nowhere");
            }
        }
    }
}

#[test]
fn a_row_is_changed_by_its_words() {
    let (data, rows) = everything();
    let row = &rows.iter().find(|(name, _)| name == "sixteen/cha-ching").unwrap().1;
    let parts = |row: &Value| shown(&read(&data, row, "en")["parts"]);

    let tacos = put(&data, row, "blanks.coin.start", &json!("picture:🌮")).unwrap().row;
    assert!(parts(&tacos).contains("[rain] [🌮]") || parts(&tacos).contains("[🌮]"), "{}", parts(&tacos));

    let said = put(&data, row, "when.0", &json!("said")).unwrap().row;
    assert_eq!(said["when"], json!([{"on": "said"}]));
    let words = read(&data, &said, "en");
    let asked = all_parts(&words).into_iter().find(|part| part["at"] == "when.0.if.words").expect("a place for the phrase");
    assert_eq!(asked["kind"], "words");
    let phrase = put(&data, &said, "when.0.if.words", &json!("money time")).unwrap().row;
    assert!(parts(&phrase).starts_with("When [I say] “[money time]”"), "{}", parts(&phrase));

    let longer = add(&data, row, "do.+", &json!({"play": "sound:tada"})).unwrap().row;
    assert_eq!(longer["do"].as_array().unwrap().len(), row["do"].as_array().unwrap().len() + 1);
    let between = add(&data, row, "do.0", &json!({"play": "sound:tada"})).unwrap().row;
    assert_eq!(between["do"][1]["play"], "sound:tada");
    let shorter = drop(&data, &between, "do.1").unwrap().row;
    assert_eq!(shorter, check::check(&data, row).row);

    let quiet = put(&data, row, "do.1.with.material", &Value::Null).unwrap().row;
    assert!(quiet["do"][1]["with"].get("material").is_none());
    let silent = put(&data, row, "do.0.play", &Value::Null).unwrap().row;
    assert_eq!(silent["do"][0]["play"], "{coin}");

    let one = json!({"words": "Pop.", "do": [{"play": "sound:pop"}]});
    assert!(drop(&data, &one, "do.0").is_err(), "a moment needs a step");
    assert!(put(&data, &one, "do.7.play", &json!("sound:pop")).is_err());
    let full = (0..30).fold(Ok(one.clone()), |row, _| row.and_then(|row| add(&data, &row, "do", &json!({"play": "sound:pop"})).map(|checked| checked.row)));
    assert!(full.unwrap_err().contains("24"));
}

/// Somebody who puts tacos in place of the coins has a taco on the tile, and a moment that is called so.
/// A word that opens a list opens one with something in it, and each thing in it is called what a person calls it.
#[test]
fn every_choice_has_words() {
    let (data, rows) = everything();
    let (mut kinds, mut wrong): (Vec<String>, Vec<String>) = Default::default();
    for (name, row) in &rows {
        let said = read(&data, row, "en");
        for part in all_parts(&said).into_iter().filter(|part| part["choices"].is_array() || part["kind"] == "choice") {
            let list = |of: &str| part[of].as_array().cloned().unwrap_or_default();
            let (choices, names, value) = (list("choices"), list("names"), &part["value"]);
            let called: Vec<&str> = names.iter().filter_map(Value::as_str).collect();
            let kind = part["kind"].as_str().unwrap_or_default();
            // What it is now stands among them, unless it is several at once, a place or a thing of its own, or called after somebody.
            let own = value.is_array() || value.is_null() || value.as_str().is_some_and(|value| value.starts_with('{')) || ["who", "place"].contains(&kind);
            let faults = [
                (choices.len() < 2 || choices.len() != names.len(), "opens too little"),
                (called.iter().any(|name| name.is_empty() || name.starts_with(char::is_lowercase) || name.contains(['{', '}', '_'])), "isn't what a person says"),
                ((0..called.len()).any(|at| called[..at].contains(&called[at])), "says one thing twice"),
                (!own && !choices.contains(value), "leaves out what it is now"),
            ];
            wrong.extend(faults.iter().filter(|(is, _)| *is).map(|(_, why)| format!("{name}: “{}” {why}. {value} of {choices:?}, called {called:?}", part["words"])));
            kinds.push(part["at"].as_str().unwrap_or_default().to_string());
        }
    }
    assert!(wrong.is_empty(), "{} of {}:\n{}", wrong.len(), kinds.len(), wrong.join("\n"));
    assert!(["blanks.", "who", "how.quiet"].iter().all(|kind| kinds.iter().any(|at| at.starts_with(kind))), "{kinds:?}");
}

#[test]
fn a_day_is_picked_and_a_date_is_read() {
    let (data, _) = everything();
    let row = json!({ "name": "New year", "words": "A coin at midnight.", "when": [{ "on": "time", "if": { "at": "00:00", "date": "01-01" } }, { "on": "time", "if": { "at": "17:00", "day": "friday" } }], "do": [{ "play": "picture:gold-coin" }] });
    let said = read(&data, &row, "en");
    let words = shown(&said["parts"]).replace(['[', ']'], "");
    assert!(words.contains("midnight on January 1") && words.contains("5 pm on a Friday"), "{words}");
    let day = all_parts(&said).into_iter().find(|part| part["words"] == "Friday").expect("the day can be tapped").clone();
    assert_eq!((&day["kind"], &day["value"], &day["choices"][0], &day["names"][0]), (&json!("choice"), &json!("Friday"), &json!("Monday"), &json!("Monday")));
    // The field begins with what the sentence says, and what is typed there is read as people write it.
    let typed = |said: &Value, words: &str| {
        let part = all_parts(said).into_iter().find(|part| part["words"] == words).unwrap_or_else(|| panic!("{words}")).clone();
        [part["at"].clone(), part["kind"].clone(), part["value"].clone(), part["shows"].clone()]
    };
    assert_eq!(typed(&said, "January 1"), [json!("when.0.if.date"), json!("date"), json!("01-01"), json!("January 1")]);
    assert_eq!(typed(&said, "5 pm"), [json!("when.1.if.at"), json!("time"), json!("17:00"), json!("5 pm")]);
    let later = put(&data, &row, "when.1.if.at", &json!("5:30 pm")).unwrap().row;
    let later = put(&data, &later, "when.0.if.date", &json!("4th of July")).unwrap().row;
    assert_eq!((&later["when"][1]["if"]["at"], &later["when"][0]["if"]["date"]), (&json!("17:30"), &json!("07-04")));
}

#[test]
fn a_blank_is_filled_in_where_it_is_kept() {
    let (data, _) = everything();
    let row = json!({ "name": "Cake", "words": "A cake.", "when": [{ "on": "birthday", "if": { "name": "{whose}", "date": "{day}" } }], "do": [{ "text": "Happy birthday, {name}" }],
        "blanks": { "whose": { "label": "Whose?", "kind": "person" }, "day": { "label": "When?", "kind": "date" } } });
    let parts = |row: &Value| read(&data, row, "en")["parts"].as_array().unwrap().iter().filter(|part| part["at"].as_str().is_some_and(|at| at.starts_with("blanks"))).cloned().collect::<Vec<_>>();
    let words = |row: &Value| shown(&read(&data, row, "en")["parts"]).replace(['[', ']', '‹', '›'], "");
    assert!(words(&row).starts_with("When it is somebody I pick’s birthday on a date I pick, "), "{}", words(&row));
    assert_eq!(parts(&row).iter().map(|part| (part["at"].as_str().unwrap(), part["kind"].as_str().unwrap())).collect::<Vec<_>>(), [("blanks.whose.start", "person"), ("blanks.day.start", "date")]);
    let row = put(&data, &row, "blanks.whose.start", &json!("Maya")).unwrap().row;
    let row = put(&data, &row, "blanks.day.start", &json!("April 17")).unwrap().row;
    assert!(words(&row).starts_with("When it is Maya’s birthday on April 17, "), "{}", words(&row));
    assert_eq!(parts(&row)[1]["shows"], "April 17");
}

#[test]
fn another_picture_is_the_icon_and_the_name_too() {
    let (mut data, _) = everything();
    data.add(&json!({"pictures": {"umbrella": {"words": "An umbrella"}}}));
    let row = json!({"id": "a", "name": "Gold coin rain", "words": "Gold coins rain, and a gold coin lands on your nose. No gold coinage!",
        "do": [{"play": "picture:gold-coin", "with": {"many": 40, "force": "fall"}}, {"play": "sound:pop"}]});
    let said = |row: &Value| [&row["name"], &row["words"], &row["icon"], &row["still"]].map(|text| text.as_str().unwrap().to_string());
    let bars = put(&data, &row, "do.0.play", &json!("picture:umbrella")).unwrap().row;
    assert_eq!(said(&bars), ["Umbrella rain", "Umbrellas rain, and an umbrella lands on your nose. No gold coinage!", "picture:umbrella", "picture:umbrella"]);
    let tacos = put(&data, &bars, "do.0.play", &json!("picture:🌮")).unwrap().row;
    assert_eq!(said(&tacos), ["🌮 rain", "🌮 rain, and 🌮 lands on your nose. No gold coinage!", "picture:🌮", "picture:🌮"]);

    // An icon somebody picked stays, and so does a name while the old picture is still somewhere in it.
    let own = put(&data, &row, "icon", &json!("symbol:star.fill")).unwrap().row;
    assert_eq!(put(&data, &own, "do.0.play", &json!("picture:umbrella")).unwrap().row["icon"], "symbol:star.fill");
    let two = json!({"id": "a", "name": "Gold coin rain", "words": "Gold coins.", "do": [{"play": "picture:gold-coin"}, {"play": "picture:gold-coin", "at": 500}]});
    let half = put(&data, &two, "do.0.play", &json!("picture:umbrella")).unwrap().row;
    assert_eq!(said(&half), ["Gold coin rain", "Gold coins.", "picture:umbrella", "picture:umbrella"]);
    let all = put(&data, &half, "do.1.play", &json!("picture:umbrella")).unwrap().row;
    assert_eq!(said(&all), ["Umbrella rain", "Umbrellas.", "picture:umbrella", "picture:umbrella"]);

    // What a blank starts with counts as the picture it shows.
    let blank = json!({"id": "a", "name": "Coins", "words": "It rains gold coins.", "blanks": {"what": {"kind": "picture", "start": "picture:gold-coin"}}, "do": [{"play": "{what}"}]});
    let filled = put(&data, &blank, "blanks.what.start", &json!("picture:umbrella")).unwrap().row;
    assert_eq!(said(&filled), ["Coins", "It rains umbrellas.", "picture:umbrella", "picture:umbrella"]);
}

/// A moment in another colour is so everywhere it was drawn in its own, and nowhere else.
#[test]
fn another_colour_goes_all_the_way_through() {
    let (data, _) = everything();
    let words = |colour: &str| json!({"text": "Hi", "with": {"look": "banner", "colour": colour}});
    let row = json!({"id": "a", "words": "Hello.", "colour": "#E8A33D", "do": [words("#e8a33d"), words("#1F7A8C")]});
    let colours = |row: &Value| [&row["colour"], &row["do"][0]["with"]["colour"], &row["do"][1]["with"]["colour"]].map(|colour| colour.as_str().unwrap().to_string());
    let blue = put(&data, &row, "colour", &json!("#2563EB")).unwrap().row;
    assert_eq!(colours(&blue), ["#2563EB", "#2563EB", "#1F7A8C"]);
    let red = put(&data, &blue, "do.0.with.colour", &json!("#E23B2E")).unwrap().row;
    assert_eq!(colours(&red), ["#2563EB", "#E23B2E", "#1F7A8C"]);
}

#[test]
fn an_end_of_a_range_may_be_a_blank() {
    let (data, _) = everything();
    let row = json!({"id": "tip", "words": "Thank you.", "when": [{"on": "tip", "if": {"amount": ["{least}", null]}}],
        "do": [{"play": "sound:bell"}, {"pick": [{"if": {"months": [2, null]}, "do": [{"text": "again"}]}]}],
        "blanks": {"least": {"label": "From how much", "kind": "number", "start": 5}}});
    let said = read(&data, &row, "en");
    let words = shown(&said["parts"]);
    assert!(words.contains("[somebody tips] for [‹5›] or more"), "{words}");
    assert!(words.contains("it has been [2] months or more"), "{words}");
}
