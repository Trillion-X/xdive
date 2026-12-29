//! Who a voice sounds like, as far as the list of its engine tells. Which fields and words tell it stands in `voice-traits.json`.

use serde_json::Value;
use std::collections::HashSet;
use std::sync::OnceLock;

fn table() -> &'static Value {
    static TABLE: OnceLock<Value> = OnceLock::new();
    TABLE.get_or_init(|| serde_json::from_str(include_str!("../../../../tools/give-each-ai-a-name-and-voice/read-data/voice-traits.json")).unwrap_or_default())
}

/// What these fields of a voice say. `labels.gender` is `gender` inside `labels`.
fn said<'a>(voice: &'a Value, fields: &str) -> Vec<&'a str> {
    let fields = table()[fields].as_array().into_iter().flatten().filter_map(Value::as_str);
    let said = fields.filter_map(|field| voice.pointer(&format!("/{}", field.replace('.', "/")))?.as_str());
    said.map(str::trim).filter(|said| !said.is_empty()).collect()
}

/// `f2` is `f`, and `af` counts only as the beginning of `af_heart`. When the words disagree, nobody knows.
fn sex_in(words: &str) -> Option<&'static str> {
    let words = words.to_lowercase();
    let parts: Vec<(&str, bool)> = words
        .split_inclusive(|c: char| !c.is_alphanumeric())
        .map(|part| (part.trim_end_matches(|c: char| !c.is_alphanumeric()), part.ends_with('_')))
        .collect();
    let has = |sex: &Value, list: &str, part: &str| sex[list].as_array().into_iter().flatten().any(|word| word == part);
    let is = |sex: &Value| {
        parts.iter().any(|(part, before)| has(sex, "words", part.trim_end_matches(|c: char| c.is_ascii_digit())) || (*before && has(sex, "before_an_underscore", part)))
    };
    let mut found = table()["sexes"].as_object()?.iter().filter(|(_, how)| is(how)).map(|(sex, _)| sex.as_str());
    found.next().filter(|_| found.next().is_none())
}

/// `female`, `male`, or None when nothing says it. `voice` is a row of a list, or only an id.
pub(crate) fn sex(voice: &Value) -> Option<&'static str> {
    let names = [Some(voice), voice.get("id"), voice.get("name"), voice.get("label")];
    said(voice, "sex_fields").into_iter().chain(names.into_iter().flatten().filter_map(Value::as_str)).find_map(sex_in)
}

/// The language and the accent, when the list says them.
pub(crate) fn language(voice: &Value) -> Option<String> {
    Some(said(voice, "language_fields").join(" ")).filter(|said| !said.is_empty())
}

/// How much two of them have in common: `en-GB` and `en-US` one thing, `en-GB` and `en_gb` two.
pub(crate) fn in_common(one: &str, other: &str) -> usize {
    let parts = |said: &str| said.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|part| !part.is_empty()).map(String::from).collect::<HashSet<_>>();
    parts(one).intersection(&parts(other)).count()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_sex_of_a_voice_is_what_its_list_says_else_what_its_id_or_name_says() {
        let table = [
            (json!({ "id": "x", "sex": "female" }), Some("female")),
            (json!({ "id": "x", "gender": "M" }), Some("male")),
            (json!({ "id": "female-2", "labels": { "gender": "male" } }), Some("male")),
            (json!({ "id": "bm_george", "gender": "unsaid" }), Some("male")),
            (json!("en-us-f"), Some("female")),
            (json!("en-us-m3"), Some("male")),
            (json!("Female 2"), Some("female")),
            (json!("record:voice:some-af_heart"), Some("female")),
            (json!("am_puck"), Some("male")),
            (json!({ "id": "v7", "label": "Calm woman" }), Some("female")),
            (json!({ "id": "v7", "name": "Man, older" }), Some("male")),
            // Words that only look like it.
            (json!("am-ann"), None),
            (json!("human"), None),
            (json!("emma"), None),
            (json!("f-or-m"), None),
            (json!({ "id": "lewis", "label": "Lewis" }), None),
        ];
        for (voice, is) in table {
            assert_eq!(sex(&voice), is, "{voice}");
        }
    }

    #[test]
    fn a_language_is_known_only_where_the_list_says_it() {
        assert_eq!(language(&json!({ "id": "en-us-f" })), None);
        assert_eq!(language(&json!({ "language": "en", "labels": { "accent": "british" } })).as_deref(), Some("en british"));
        assert_eq!((in_common("en-GB", "en_gb"), in_common("en-GB", "en-US"), in_common("en", "de")), (2, 1, 0));
    }
}
