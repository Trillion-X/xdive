//! The words of one language: templates, times, sizes, nouns. All of it comes from `sentences.json` and the rows.

use serde_json::Value;

use crate::data::Data;

use crate::fill::capital;

#[derive(Clone, Copy)]
pub(super) struct Words<'a> {
    pub data: &'a Data,
    lang: &'a Value,
}

impl<'a> Words<'a> {
    /// The words of a language, or of English when nobody wrote that one.
    pub fn of(data: &'a Data, lang: &str) -> Option<Words<'a>> {
        let lang = data.row("sentences", lang).or_else(|| data.row("sentences", "en"))?;
        Some(Words { data, lang })
    }

    pub fn entry(&self, path: &str) -> &'a Value {
        path.split('/').fold(self.lang, |value, key| &value[key])
    }

    /// A template or a word, by its path, such as `how/rest`.
    pub fn s(&self, path: &str) -> &'a str {
        self.entry(path).as_str().unwrap_or_default()
    }

    /// A template with its names filled in.
    pub fn with(&self, path: &str, names: &[(&str, &str)]) -> String {
        names.iter().fold(self.s(path).to_string(), |out, (name, value)| out.replace(&format!("{{{name}}}"), value))
    }

    /// What a row of a table is called in a sentence: this language's own word, else the row's `say`.
    pub fn own(&self, table: &str, id: &str) -> Option<&'a str> {
        let said = self.lang["words"][table][id].as_str();
        said.or_else(|| self.data.row(table, id)?.get("say")?.as_str())
    }

    /// A light or a material: its own word, else its id as words.
    pub fn plain_of(&self, table: &str, id: &str) -> String {
        self.own(table, id).map_or_else(|| plain(id), str::to_string)
    }

    pub fn join(&self, list: &[String], last: &str) -> String {
        match list {
            [] => String::new(),
            [one] => one.clone(),
            [some @ .., end] => format!("{}{}{end}", some.join(self.s("comma")), self.s(last)),
        }
    }

    /// The words of the first band that the number still fits in. The last band takes the rest.
    pub fn band(&self, name: &str, number: f64) -> &'a str {
        let bands = self.entry(name).as_array().map(Vec::as_slice).unwrap_or_default();
        let band = bands.iter().find(|band| number <= band[0].as_f64().unwrap_or_default()).or(bands.last());
        band.and_then(|band| band[1].as_str()).unwrap_or_default()
    }

    /// "from 0:08 to 0:21", "from 1:05.5".
    pub fn part(&self, (from, to): (f64, Option<f64>)) -> String {
        let clock = |ms: f64| {
            let tenths = (ms / 100.0).round() as u64;
            let tenth = if tenths % 10 == 0 { String::new() } else { format!(".{}", tenths % 10) };
            format!("{}:{:02}{tenth}", tenths / 600, tenths / 10 % 60)
        };
        match to {
            Some(to) => self.with("cut", &[("from", &clock(from)), ("to", &clock(to))]),
            None => self.with("cut_from", &[("from", &clock(from))]),
        }
    }

    /// "half a second", "4 seconds", "2 and a half minutes".
    pub fn time(&self, ms: f64) -> String {
        if ms < 350.0 {
            return self.s("time/blink").into();
        }
        if ms < 750.0 {
            return self.s("time/half_second").into();
        }
        let (size, one, unit, units) = match ms {
            ms if ms < 59_500.0 => (1000.0, "time/second", "time/second_unit", "time/seconds_unit"),
            ms if ms < 3_570_000.0 => (60_000.0, "time/minute", "time/minute_unit", "time/minutes_unit"),
            ms if ms < 86_400_000.0 => (3_600_000.0, "time/hour", "time/hour_unit", "time/hours_unit"),
            _ => return self.s("time/day").into(),
        };
        let halves = (ms / size * 2.0).round() / 2.0;
        if ms == 30_000.0 {
            return self.s("time/half_minute").into();
        }
        if halves == 0.5 {
            return self.s("time/half_hour").into();
        }
        if halves == 1.0 {
            return self.s(one).into();
        }
        if halves == 1.5 {
            return self.with("time/one_and_half", &[("unit", self.s(unit))]);
        }
        let n = format!("{:.0}", halves.floor());
        if halves.fract() != 0.0 {
            return self.with("time/and_half", &[("n", &n), ("unit", self.s(units))]);
        }
        self.with(&units.replace("_unit", ""), &[("n", &n)])
    }

    /// A length after "every": "every minute", "every half second".
    pub fn how_often(&self, ms: f64) -> String {
        let time = self.time(ms);
        let begins = self.entry("after_every").as_object().into_iter().flatten();
        let shorter = begins.into_iter().find_map(|(long, short)| Some(format!("{}{}", short.as_str()?, time.strip_prefix(long.as_str())?)));
        shorter.unwrap_or(time)
    }

    /// "22:00" is "10 pm". Anything else stays as it is written.
    pub fn clock(&self, at: &str) -> String {
        let Some((hour, minute)) = at.split_once(':').and_then(|(h, m)| Some((h.parse::<u32>().ok()?, m.parse::<u32>().ok()?))) else {
            return at.into();
        };
        if minute == 0 && hour % 12 == 0 {
            return self.s(if hour == 0 { "clock/midnight" } else { "clock/noon" }).into();
        }
        let h = match hour % 12 {
            0 => 12,
            h => h,
        };
        let h = if minute == 0 { h.to_string() } else { format!("{h}:{minute:02}") };
        self.with(if hour < 12 { "clock/am" } else { "clock/pm" }, &[("h", &h)])
    }

    /// What a `time` or a `date` says. Anything else stays as it is written.
    pub fn when(&self, kind: &str, start: &str) -> String {
        match kind {
            "time" => self.clock(start),
            "date" => self.date(start).unwrap_or_else(|| start.into()),
            _ => start.into(),
        }
    }

    /// "12-25" as "December 25".
    fn date(&self, day: &str) -> Option<String> {
        let (month, day) = day.split_once('-')?;
        let month = self.entry("months")[month.parse::<usize>().ok()?.checked_sub(1)?].as_str()?;
        Some(self.with("date", &[("month", month), ("day", day.trim_start_matches('0'))]))
    }

    pub fn ordinal(&self, n: u64) -> String {
        match self.entry("ordinals")[n as usize].as_str() {
            Some(word) if n > 0 => word.into(),
            _ => self.with("ordinal_end", &[("n", &n.to_string())]),
        }
    }

    /// The name of a colour near this one.
    pub fn colour(&self, hex: &str) -> String {
        let parts = |hex: &str| -> Option<[i32; 3]> {
            let at = |from: usize| i32::from_str_radix(hex.get(from..from + 2)?, 16).ok();
            Some([at(1)?, at(3)?, at(5)?])
        };
        let Some(wanted) = parts(hex) else { return hex.into() };
        let far = |known: &Value| {
            let known = known[0].as_str().and_then(parts).unwrap_or_default();
            // The eye tells greens apart best and blues worst.
            (0..3).map(|i| [3, 4, 2][i] * (wanted[i] - known[i]).pow(2)).sum::<i32>()
        };
        let near = self.entry("colours").as_array().into_iter().flatten().min_by_key(|known| far(known));
        near.and_then(|near| near[1].as_str()).unwrap_or(hex).into()
    }

    /// "a gold coin", "gold coins", "a ka-ching", "🌮".
    pub fn noun(&self, kind: &str, name: &str, many: bool) -> String {
        if kind == "moment" {
            let called = self.data.row("moments", name).and_then(|row| row["name"].as_str());
            return self.with("noun/moment", &[("x", called.unwrap_or(&plain(name)))]);
        }
        // Every video is one of theirs, and is called what they call it.
        if let Some(called) = Some(kind).filter(|kind| *kind == "video").and_then(|_| self.data.row("videos", name)?["words"].as_str()) {
            return self.with("noun/video", &[("x", called)]);
        }
        if let Some(own) = self.own(&format!("{kind}s"), name) {
            let (one, several) = own.split_once('|').unwrap_or((own, own));
            return if many { several } else { one }.into();
        }
        // An emoji is its own name, and read aloud it says what it is.
        if !name.is_ascii() {
            return name.into();
        }
        let name = plain(name);
        if kind == "picture" && many {
            return self.plural(&name);
        }
        let template = self.entry("noun")[kind].as_str().unwrap_or_else(|| self.s("noun/other"));
        self.article(template, &name)
    }

    /// A template with `{x}`, with "a" made "an" where the next word asks for it.
    pub fn article(&self, template: &str, x: &str) -> String {
        for (a, an) in self.entry("article_before_vowel").as_object().into_iter().flatten() {
            let before = format!("{a}{{x}}");
            if x.starts_with(['a', 'e', 'i', 'o', 'u']) && (template.starts_with(&before) || template.contains(&format!(" {before}"))) {
                return template.replace(&before, &format!("{}{x}", an.as_str().unwrap_or(a)));
            }
        }
        template.replace("{x}", x)
    }

    /// "a gold coin" is "gold coin" after "the". Gives nothing when there was no article.
    pub fn without_article(&self, words: &'a str) -> Option<&'a str> {
        let articles = self.entry("article_before_vowel").as_object();
        let both = articles.into_iter().flatten().flat_map(|(a, an)| [Some(a.as_str()), an.as_str()]);
        both.flatten().find_map(|article| words.strip_prefix(article))
    }

    /// The text with the new picture's name wherever it named the old one, as one or as many.
    pub fn renamed(&self, text: &str, old: &str, new: &str) -> String {
        let forms = |id: &str| {
            let one = self.noun("picture", id, false);
            let articles = self.entry("article_before_vowel").as_object().into_iter().flatten().flat_map(|(a, an)| [a.as_str(), an.as_str().unwrap_or(a)]);
            let bare = articles.into_iter().find_map(|article| one.strip_prefix(article)).unwrap_or(&one).to_string();
            [self.noun("picture", id, true), one, bare]
        };
        let names: Vec<(String, String)> = forms(old).into_iter().map(|name| name.to_lowercase()).zip(forms(new)).collect();
        let (small, mut out, mut at) = (text.to_lowercase(), String::new(), 0);
        while let Some(letter) = text[at..].chars().next() {
            let in_a_word = |letter: Option<char>| letter.is_some_and(char::is_alphanumeric);
            let fits = |was: &str| {
                let is_whole = text.get(at + was.len()..).is_some_and(|rest| !in_a_word(rest.chars().next()));
                is_whole && !in_a_word(text[..at].chars().next_back()) && small.get(at..).is_some_and(|rest| rest.starts_with(was))
            };
            match names.iter().filter(|(was, _)| fits(was)).max_by_key(|(was, _)| was.len()) {
                Some((was, is)) => {
                    out += &if letter.is_uppercase() { capital(is) } else { is.clone() };
                    at += was.len();
                }
                None => {
                    out.push(letter);
                    at += letter.len_utf8();
                }
            }
        }
        out
    }

    fn plural(&self, name: &str) -> String {
        for rule in self.entry("plural").as_array().into_iter().flatten() {
            if let (Some(end), Some(new)) = (rule[0].as_str(), rule[1].as_str()) {
                if let Some(stem) = name.strip_suffix(end) {
                    return format!("{stem}{new}");
                }
            }
        }
        name.into()
    }
}

/// An id as words: `gold-coin` is "gold coin", `clip.mark` is "clip mark".
pub(super) fn plain(id: &str) -> String {
    id.replace(['-', '.', '_'], " ")
}
