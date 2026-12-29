//! Who a voice sounds like, as far as the list of its engine tells. Which fields and words tell it stands in `voice-traits.json`.

use serde_json::Value;
use std::cmp::Reverse;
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

/// The first word that is a language: `en` in `en-us-m2`, `ja` in "Japanese 2" and in `jf_alpha`.
fn language_in(words: &str) -> Option<&'static str> {
    let languages = table()["languages"].as_object()?;
    words.to_lowercase().split_inclusive(|c: char| !c.is_alphanumeric()).find_map(|part| {
        let word = part.trim_end_matches(|c: char| !c.is_alphanumeric());
        let is = |names: &Value| names.as_array().is_some_and(|names| names.iter().any(|name| name == word));
        let by_letters = || table()["languages_before_an_underscore"][word].as_str().filter(|_| part.ends_with('_'));
        languages.iter().find(|(code, names)| *code == word || is(names)).map(|(code, _)| code.as_str()).or_else(by_letters)
    })
}

/// The language and the accent when the list says them, else the language that its id or name says.
pub(crate) fn language(voice: &Value) -> Option<String> {
    let names = [Some(voice), voice.get("id"), voice.get("name"), voice.get("label")];
    let said = Some(said(voice, "language_fields").join(" ")).filter(|said| !said.is_empty());
    said.or_else(|| names.into_iter().flatten().filter_map(Value::as_str).find_map(language_in).map(String::from))
}

/// The first language of whoever uses this computer, as it was when xdive started: "de-CH", or "en_US".
pub(crate) fn language_of_the_person() -> Option<&'static str> {
    static LANGUAGE: OnceLock<Option<String>> = OnceLock::new();
    LANGUAGE.get_or_init(|| first_language(|name| std::env::var(name).ok())).as_deref()
}

#[cfg(target_os = "macos")]
fn first_language(_: impl Fn(&str) -> Option<String>) -> Option<String> {
    use std::ffi::{c_char, c_void, CStr};
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFLocaleCopyPreferredLanguages() -> *const c_void;
        fn CFArrayGetCount(array: *const c_void) -> isize;
        fn CFArrayGetValueAtIndex(array: *const c_void, at: isize) -> *const c_void;
        fn CFStringGetCString(string: *const c_void, into: *mut c_char, size: isize, encoding: u32) -> u8;
        fn CFRelease(it: *const c_void);
    }
    const UTF8: u32 = 0x0800_0100;
    let mut words = [0 as c_char; 64];
    unsafe {
        let all = CFLocaleCopyPreferredLanguages();
        if all.is_null() {
            return None;
        }
        let is_said = CFArrayGetCount(all) > 0 && CFStringGetCString(CFArrayGetValueAtIndex(all, 0), words.as_mut_ptr(), words.len() as isize, UTF8) != 0;
        CFRelease(all);
        is_said.then(|| CStr::from_ptr(words.as_ptr()).to_string_lossy().into_owned()).filter(|said| !said.is_empty())
    }
}

#[cfg(not(target_os = "macos"))]
fn first_language(said: impl Fn(&str) -> Option<String>) -> Option<String> {
    let name = |said: String| said.split(['.', '@']).next().map(str::trim).filter(|name| !matches!(*name, "" | "C" | "POSIX")).map(String::from);
    ["LC_ALL", "LC_MESSAGES", "LANG"].into_iter().find_map(|from| name(said(from)?))
}

/// How far a voice is from the language that is wanted: 0 has it, 1 may have it, 2 has another. Among those the one with more in
/// common is closer: to `en-GB` that is `en_gb` before `en-US`.
pub(crate) fn from_language(wanted: Option<&str>, is: Option<&str>) -> (u8, Reverse<usize>) {
    let parts = |said: &str| said.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|part| !part.is_empty()).map(String::from).collect::<HashSet<_>>();
    let in_common = wanted.zip(is).map_or(0, |(wanted, is)| parts(wanted).intersection(&parts(is)).count());
    let far = wanted.and_then(language_in).zip(is.and_then(language_in)).map_or(1, |(wanted, is)| if wanted == is { 0 } else { 2 });
    (far, Reverse(in_common))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_person_speaks_the_first_language_of_their_computer() {
        let is = language_of_the_person();
        assert!(is.is_none_or(|said| said.len() > 1 && !said.contains('.')) && is == language_of_the_person(), "{is:?}");
        #[cfg(not(target_os = "macos"))]
        for (said, is) in [
            ([None, None, Some("de_CH.UTF-8")], Some("de_CH")),
            ([Some("C.UTF-8"), Some("POSIX"), Some("fr_FR@euro")], Some("fr_FR")),
            ([Some("ja_JP.eucJP"), Some("en_US.UTF-8"), None], Some("ja_JP")),
            ([Some(""), Some("C"), None], None),
        ] {
            let of = |name: &str| said[["LC_ALL", "LC_MESSAGES", "LANG"].iter().position(|one| *one == name).unwrap()].map(String::from);
            assert_eq!(first_language(of).as_deref(), is, "{said:?}");
        }
    }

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
    fn the_language_of_a_voice_is_what_its_list_says_else_what_its_id_or_name_says() {
        let table = [
            (json!({ "language": "en", "labels": { "accent": "british" } }), Some("en british")),
            (json!({ "id": "ja-f", "language": "Korean" }), Some("Korean")),
            (json!("ja-f"), Some("ja")),
            (json!("en-us-m2"), Some("en")),
            (json!("es-ar"), Some("es")),
            (json!("record:voice:pokka-fa"), Some("fa")),
            (json!({ "id": "x", "name": "German 2" }), Some("de")),
            (json!("af_heart"), Some("en")),
            (json!("record:voice:kokoro-jf_alpha"), Some("ja")),
            // Words that only look like it.
            (json!("if-ever"), None),
            (json!("fable"), None),
            (json!("voice-no-3"), None),
        ];
        for (voice, is) in table {
            assert_eq!(language(&voice).as_deref(), is, "{voice}");
        }
        let far = |is: Option<&str>| from_language(Some("en-GB"), is);
        assert!(far(Some("en_gb")) < far(Some("English")) && far(Some("en-US")) < far(None) && far(None) < far(Some("de")));
        assert_eq!(from_language(None, Some("de")).0, 1, "nobody said what is wanted");
    }
}
