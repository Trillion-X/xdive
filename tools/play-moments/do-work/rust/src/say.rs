//! A row as a sentence people can read and change by tapping its words. The words are in `sentences.json`.

mod edit;
mod steps;
mod text;
mod words;

use serde_json::{json, Map, Value};

use crate::check::{self, thing_of};
use crate::data::{Data, Row, ME};
use crate::fill::in_words;
use crate::needs;
use crate::fill::capital;
use text::{asking, phrase, Tap, Text};
use words::{plain, Words};

pub use edit::{add, drop, put};

/// `{"parts": […], "folded": false, "lines": [], "words": "the whole of it as plain text", "head": […]}`. `head`: what it is
/// called and how it looks.
/// A long row is folded: `parts` says what it is, and `lines` holds one sentence for each thing it does.
pub fn read(data: &Data, row: &Value, lang: &str) -> Value {
    let row = check::check(data, row).row;
    let (Some(row), Some(words)) = (row.as_object(), Words::of(data, lang)) else {
        return json!({"parts": [], "folded": false, "lines": [], "words": ""});
    };
    let mut teller = Teller::new(words, row);
    let mut said = teller.read();
    said["head"] = json!(teller.head().0);
    mark_what_may_go(data, &Value::Object(row.clone()), &mut said);
    said
}

/// What a row waits for, in words: "When somebody buys something". None: only a click on it starts it.
pub fn comes(data: &Data, row: &Value, lang: &str) -> Option<String> {
    let row = row.as_object()?;
    let waits: Vec<_> = list_at("when", row.get("when")).into_iter().filter(|(_, trigger)| trigger.get("on").is_some_and(|on| on != "tap")).collect();
    if waits.is_empty() {
        return None;
    }
    let mut said = Teller::new(Words::of(data, lang)?, row).starts_with(waits);
    said.end_at_the_comma();
    Some(said.capital().words())
}

/// `"may_go": true` on every part that `null` can take out.
fn mark_what_may_go(data: &Data, row: &Value, said: &mut Value) {
    let mark = |parts: &mut Value| {
        for part in parts.as_array_mut().into_iter().flatten() {
            if part["at"].as_str().is_some_and(|at| edit::may_go(data, row, at)) {
                part["may_go"] = json!(true);
            }
        }
    };
    mark(&mut said["parts"]);
    for line in said["lines"].as_array_mut().into_iter().flatten() {
        mark(&mut line["parts"]);
    }
}

/// Says one row.
struct Teller<'a> {
    w: Words<'a>,
    row: &'a Row,
    /// The short way: what matters, without the fine settings. Those stay in the lines.
    brief: bool,
}

impl<'a> Teller<'a> {
    fn new(w: Words<'a>, row: &'a Row) -> Teller<'a> {
        Teller { w, row, brief: false }
    }

    fn read(&mut self) -> Value {
        let many = self.w.entry("fold_at_steps").as_u64().unwrap_or(10) as usize;
        let mut steps = 0;
        check::every_step(self.row, &mut |_| steps += 1);
        let lines: Vec<Value> = self.lines().into_iter().map(|(at, line)| json!({"at": at, "parts": line.0})).collect();
        for brief in [false, true] {
            if steps >= many {
                break;
            }
            self.brief = brief;
            let limit = if brief { "longest_short" } else { "longest" };
            let long = self.w.entry(limit).as_u64().unwrap_or(440) as usize;
            let whole = Text::joined(self.sentences(), " ", " ");
            if whole.words().chars().count() <= long {
                return json!({"words": whole.words(), "parts": whole.0, "folded": false, "short": brief, "lines": lines});
            }
        }
        let what = self.what_it_is();
        json!({"words": what.words(), "parts": what.0, "folded": true, "short": true, "lines": lines})
    }

    /// Its icon, name, group and colour, each to be tapped.
    fn head(&self) -> Text {
        phrase(self.w.s("head"), None, &mut |name| {
            let value = self.row.get(name).cloned().unwrap_or_default();
            let own = value.as_str().unwrap_or_default();
            let (kind, words) = match name {
                "icon" => (name, self.w.s("its_icon").to_string()),
                "colour" if own.is_empty() => (name, self.w.s("no_colour").to_string()),
                "colour" => (name, self.w.colour(own)),
                "group" => (name, own.to_string()),
                _ => ("words", own.to_string()),
            };
            (!words.is_empty()).then(|| Text::tapped(&words, Tap::new(name, kind, value.clone())))
        })
    }

    /// Too much for one breath: the row's own sentence, and one with what people change most.
    fn what_it_is(&self) -> Text {
        let mut out = self.written("words", self.row.get("words").and_then(Value::as_str).unwrap_or_default(), false);
        if !out.words().ends_with(|last| self.w.s("ends_a_sentence").contains(last)) {
            out.plain(self.w.s("stop"));
        }
        let triggers = list_at("when", self.row.get("when"));
        let often = triggers.first().is_some_and(|(_, t)| t.contains_key("nth"));
        let when = self.first_triggers();
        let template = self.w.s(if often { "it_starts_nth" } else { "it_starts" });
        let mut starts = phrase(template, None, &mut |name| matches!(name, "when" | "nth").then(|| when.clone()));
        let (who, place) = self.for_whom();
        starts.add(self.w.s("comma"), who);
        if self.place_of_row() != "screen" {
            starts.add(self.w.s("comma"), place);
        }
        starts.add(self.w.s("comma"), self.blanks());
        self.stop(&mut starts);
        out.add(" ", starts.capital());
        out
    }

    /// "With 🍡 and “the trip”": what the row asks to have filled in, in the order the moment uses it.
    fn blanks(&self) -> Text {
        let part = |name: &str| self.row.get(name).map(Value::to_string).unwrap_or_default();
        let (when, story) = (part("when"), ["do", "while", "ends", "goodbye"].map(part).concat());
        // What the trigger has already said is not said again.
        let mut blanks: Vec<_> = self.row.get("blanks").and_then(Value::as_object).into_iter().flatten().filter(|(name, _)| !when.contains(&format!("{{{name}}}"))).collect();
        blanks.sort_by_key(|(name, _)| story.find(&format!("{{{name}}}")).unwrap_or(usize::MAX));
        let each: Vec<Text> = blanks.into_iter().map(|(name, blank)| {
            let kind = blank["kind"].as_str().unwrap_or("words");
            let mut many = false;
            check::every_step(self.row, &mut |step| {
                let uses = step.get("play").and_then(Value::as_str).is_some_and(|play| play == format!("{{{name}}}"));
                many |= uses && step.get("with").is_some_and(|with| with["many"].is_string() || with["many"].as_f64() > Some(1.0));
            });
            Text::tapped(&self.blank_words(kind, &blank["start"], many), self.blank_tap(name, kind, blank))
        }).collect();
        if each.is_empty() {
            return Text::default();
        }
        let all = Text::joined(each, self.w.s("comma"), self.w.s("and"));
        phrase(self.w.s("with_blanks"), None, &mut |name| (name == "list").then(|| all.clone()))
    }

    /// What a blank holds now. One that has a list of its own offers that.
    fn blank_tap(&self, name: &str, kind: &str, blank: &Value) -> Tap {
        let tap = self.as_said(Tap::new(format!("blanks.{name}.start"), kind, blank["start"].clone()), kind, &blank["start"]);
        let own: Vec<&str> = blank["choices"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
        if own.is_empty() { tap } else { self.choose(tap, own, plain) }
    }

    /// Where a time or a date is typed, the field begins with the words of the sentence. They are read back as they stand.
    fn as_said(&self, tap: Tap, kind: &str, value: &Value) -> Tap {
        match value.as_str().filter(|_| matches!(kind, "time" | "date")) {
            Some(value) => tap.and("shows", json!(self.w.when(kind, value))),
            None => tap,
        }
    }

    fn blank_words(&self, kind: &str, start: &Value, many: bool) -> String {
        let picked = |table: &str| self.w.entry(table)[kind].as_str().unwrap_or_else(|| self.w.s(&format!("{table}/other"))).to_string();
        let start = if start.as_str() == Some("") { &Value::Null } else { start };
        match start {
            Value::Null if self.w.data.is_one_of("play", kind) => picked("picked_blank"),
            Value::Null => picked("typed_blank"),
            Value::String(start) => match start.split_once(':').filter(|(kind, _)| self.w.data.is_one_of("play", kind)) {
                Some((kind, id)) => self.w.noun(kind, id, many),
                None if kind == "colour" => self.w.colour(start),
                None if matches!(kind, "time" | "date") => self.w.when(kind, start),
                None => self.w.with("quoted_blank", &[("x", self.slots(start).trim_end_matches('.'))]),
            },
            other => in_words(other),
        }
    }

    /// A full stop, unless a quotation has just ended the sentence for us.
    fn stop(&self, sentence: &mut Text) {
        let words = sentence.words();
        let mut last = words.chars().rev();
        let quoted = last.next() == Some('”') && last.next().is_some_and(|inside| self.w.s("ends_a_sentence").contains(inside));
        if !quoted {
            sentence.plain(self.w.s("stop"));
        }
    }

    /// At most three: what happens, what it listens for, and how it ends.
    fn sentences(&self) -> Vec<Text> {
        let mut first = self.start_of_it();
        let (who, place) = self.for_whom();
        first.add("", self.do_list("do", self.row.get("do"), who, place));
        let listens: Vec<Text> = self.listens().into_iter().map(|(_, line)| line).collect();
        let second = Text::joined(listens, self.w.s("semicolon"), self.w.s("semicolon"));
        let (mut third, mut fourth) = (self.ends(), self.how());
        // Three sentences at most. When all three are taken, how it behaves shares the last one.
        if !second.is_empty() && !third.is_empty() {
            third.add(self.w.s("semicolon"), std::mem::take(&mut fourth));
        }
        [first, second, third, fourth].into_iter().filter(|sentence| !sentence.is_empty()).map(|mut sentence| {
            self.stop(&mut sentence);
            sentence.capital()
        }).collect()
    }

    /// One line for each thing, when the whole is too long to be one breath.
    fn lines(&self) -> Vec<(String, Text)> {
        let mut lines = Vec::new();
        let mut first = self.start_of_it();
        let (mut beside, place) = self.for_whom();
        beside.add(self.w.s("comma"), place);
        if beside.is_empty() {
            first.end_at_the_comma();
        }
        first.add("", beside);
        if !first.is_empty() {
            lines.push(("when".to_string(), first));
        }
        for (at, step) in list_at("do", self.row.get("do")) {
            lines.push((at.clone(), self.step(&at, step, Vec::new(), Text::default())));
        }
        lines.extend(self.listens());
        lines.push(("ends".to_string(), self.ends()));
        lines.push(("how".to_string(), self.how()));
        lines.retain(|(_, line)| !line.is_empty());
        lines.into_iter().map(|(at, mut line)| {
            self.stop(&mut line);
            (at, line.capital())
        }).collect()
    }

    /// "When somebody buys something, " — with nothing written, it is a tap.
    fn start_of_it(&self) -> Text {
        let triggers = list_at("when", self.row.get("when"));
        if triggers.is_empty() { self.opening("when", self.first_triggers()) } else { self.starts_with(triggers) }
    }

    fn starts_with(&self, triggers: Vec<(String, &Row)>) -> Text {
        // One that happens only every so often says so itself: "every 10th time".
        let template = if triggers.first().is_some_and(|(_, t)| t.contains_key("nth")) { "nth_when" } else { "when" };
        self.opening(template, self.any_of(triggers))
    }

    /// What starts it. With nothing written, it is a tap.
    fn first_triggers(&self) -> Text {
        let triggers = list_at("when", self.row.get("when"));
        if !triggers.is_empty() {
            return self.any_of(triggers);
        }
        let tap = json!({"on": "tap"});
        self.trigger("when.0", tap.as_object().unwrap_or(&Map::new()))
    }

    /// The opening of a sentence, up to where the steps begin.
    fn opening(&self, template: &str, when: Text) -> Text {
        phrase(self.w.s(template).trim_end_matches("{do}"), None, &mut |name| matches!(name, "when" | "nth").then(|| when.clone()))
    }

    fn any_of(&self, triggers: Vec<(String, &Row)>) -> Text {
        let or = self.w.s("or");
        let (mut each, mut at_) = (Vec::new(), 0);
        while at_ < triggers.len() {
            let (at, trigger) = &triggers[at_];
            // "I say or type …": two events that are one thing to a person, when they ask for the same.
            let next = triggers.get(at_ + 1);
            let as_one = next.and_then(|(_, next)| self.said_as_one(trigger, next));
            at_ += if as_one.is_some() { 2 } else { 1 };
            each.push(self.trigger_as(at, trigger, as_one));
        }
        Text::joined(each, or, or)
    }

    fn said_as_one(&self, one: &Row, other: &Row) -> Option<&'a str> {
        let same = one.get("if") == other.get("if") && one.get("nth").is_none() && other.get("nth").is_none();
        let merged = self.w.entry("merged").as_array()?.iter().find(|merged| {
            let events = &merged["events"];
            Some(&events[0]) == one.get("on") && Some(&events[1]) == other.get("on")
        })?;
        merged["say"].as_str().filter(|_| same)
    }

    /// Each `while`: "every time it is touched, …".
    fn listens(&self) -> Vec<(String, Text)> {
        let all = self.row.get("while").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
        all.iter().enumerate().map(|(n, listen)| {
            let at = format!("while.{n}");
            let triggers = list_at(&format!("{at}.when"), listen.get("when"));
            let template = if triggers.first().is_some_and(|(_, t)| t.contains_key("nth")) { "nth_when" } else { "every_time" };
            let mut line = self.opening(template, self.any_of(triggers));
            line.add("", self.do_list(&format!("{at}.do"), listen.get("do"), Text::default(), Text::default()));
            (at, line)
        }).collect()
    }

    fn ends(&self) -> Text {
        let triggers = list_at("ends", self.row.get("ends"));
        if triggers.is_empty() {
            return Text::default();
        }
        let ends = self.any_of(triggers);
        phrase(self.w.s("ends_line"), None, &mut |name| (name == "ends").then(|| ends.clone()))
    }

    /// The settings of the row that are not the usual ones.
    fn how(&self) -> Text {
        let each = self.w.data.in_order("limits", "how.", self.row.get("how")).into_iter().filter_map(|(name, value)| {
            let limit = format!("how.{name}");
            let fine = matches!(name.as_str(), "again" | "gather" | "line");
            if value == self.w.data.start(&limit) || (self.brief && fine) {
                return None;
            }
            let word = value.as_str().unwrap_or_default();
            let number = value.as_f64().unwrap_or_default();
            let tap = |kind: &str| Tap::new(limit.clone(), kind, value.clone());
            let ranged = |kind: &str| self.number(limit.clone(), kind, value.clone(), &limit);
            let (words, tap) = match name.as_str() {
                // A shade louder or softer than usual has no words of its own.
                "loud" if !self.w.band("row_loud", number).is_empty() => (self.w.with("how/loud", &[("x", self.w.band("row_loud", number))]), ranged("how-loud")),
                "rest" if number == 0.0 => (self.w.s("how/no_rest").to_string(), ranged("how-often")),
                "rest" => (self.w.with("how/rest", &[("time", &self.w.time(number))]), ranged("how-often")),
                "gather" if number > 0.0 => (self.w.with("how/gather", &[("time", &self.w.time(number))]), ranged("how-long")),
                "line" => (self.w.s("how/line").to_string(), ranged("number")),
                "most" => {
                    let times = value["times"].as_u64().unwrap_or(1);
                    let form = match times {
                        1 => "how/times/one",
                        2 => "how/times/two",
                        _ => "how/times/many",
                    };
                    let times = self.w.with(form, &[("n", &times.to_string())]);
                    let path = format!("how/most/{}", value["per"].as_str().unwrap_or("hour"));
                    (self.w.with(&path, &[("n", &times)]), tap("how-often"))
                }
                "quiet" | "again" => {
                    let said = |word: &str| self.w.s(&format!("how/{name}/{word}")).to_string();
                    (said(word), self.choose(tap("choice"), self.w.data.list(&limit), said))
                }
                _ => return None,
            };
            Some(Text::tapped(&words, tap))
        }).collect();
        Text::joined(each, self.w.s("comma"), self.w.s("comma"))
    }

    // ---- one trigger

    fn trigger(&self, at: &str, trigger: &Row) -> Text {
        self.trigger_as(at, trigger, None)
    }

    fn trigger_as(&self, at: &str, trigger: &Row, said_as: Option<&str>) -> Text {
        let on = trigger.get("on").and_then(Value::as_str).unwrap_or_default();
        let facts = trigger.get("if").and_then(Value::as_object);
        let event = self.w.data.row("events", on);
        let template = match (said_as.or(self.w.own("events", on)), event.and_then(|event| event["words"].as_str())) {
            (Some(own), _) => own.to_string(),
            (None, Some(words)) => words.to_lowercase(),
            (None, None) => self.w.with("heard", &[("x", &plain(on))]),
        };
        // “It is my birthday”, never “it is me’s birthday”.
        let (of, my) = (format!("}}{}", self.w.s("mine/of")), self.w.s("mine/words"));
        let is_me = |name: &str, want: &Value| name == "name" && *self.now(want) == *ME;
        let mine = template.contains(&of) && facts.and_then(|facts| facts.get("name")).is_some_and(|name| is_me("name", name));
        let template = if mine { template.replacen(&of, "}", 1) } else { template };
        let boxes = self.row.get("count").and_then(Value::as_object);
        let is_box = |name: &str| boxes.is_some_and(|boxes| boxes.contains_key(name));
        // The trigger itself, so what a new event asks for is found right under it.
        let tap = Tap::new(at, "event", on);
        let ask = |name: &str| self.fact_tap(&format!("{at}.if.{name}"), name, &Value::Null);
        let mut used: Vec<String> = Vec::new();
        // A trigger about boxes is said by the boxes alone: "the health count is 0".
        let silent = self.w.entry("said_by_its_facts").as_array().is_some_and(|events| events.iter().any(|event| event == on));
        let about_boxes = silent && facts.is_some_and(|facts| facts.keys().any(|name| is_box(name)));
        let mut out = if about_boxes {
            Text::default()
        } else {
            let mut fill = |name: &str| -> Option<Text> {
                let want = facts?.get(name)?;
                used.push(name.to_string());
                if mine && name == "name" {
                    return Some(Text::tapped(my, self.fact_tap(&format!("{at}.if.name"), name, want)));
                }
                Some(self.fact_value(at, name, want, "fill"))
            };
            asking(&template, Some(&tap), &mut fill, Some(&ask))
        };
        for (name, want) in facts.into_iter().flatten().filter(|(name, _)| !used.contains(name)) {
            let here = format!("{at}.if.{name}");
            if is_box(name) {
                let form = format!("facts/box/{}", form_of(want));
                let called = self.w.with("count/box", &[("x", &plain(name))]);
                let piece = self.ranged(&self.w.s(&form).replace("the {x} count", &called), &here, name, want);
                out.add(self.w.s(if about_boxes { "and" } else { "while_also" }), piece);
                continue;
            }
            // "For $0.01 or more" says nothing anybody means.
            let tiny = self.w.entry("facts")[name]["tiny"].as_f64();
            if tiny.is_some_and(|tiny| want[0].as_f64().is_some_and(|from| from <= tiny) && want[1].is_null()) {
                continue;
            }
            out.push(self.fact_value(at, name, want, form_of(want)));
        }
        if let Some(nth) = trigger.get("nth").and_then(Value::as_u64) {
            let piece = Text::tapped(&self.w.ordinal(nth), self.number(format!("{at}.nth"), "how-often", nth.into(), "nth"));
            return phrase(self.w.s("nth"), None, &mut |name| match name {
                "nth" => Some(piece.clone()),
                "when" => Some(out.clone()),
                _ => None,
            });
        }
        out
    }

    /// One fact of an `if`, in the form the sentence needs: inside the event, or behind it.
    fn fact_value(&self, at: &str, name: &str, want: &Value, form: &str) -> Text {
        let rule = &self.w.entry("facts")[name];
        let here = format!("{at}.if.{name}");
        let template = rule[form].as_str().map(str::to_string);
        // A range that stands inside the event's own words: "the likes reach 1000 or more".
        let range = form == "fill" && form_of(want) != "is";
        // Unless the fact's words are a piece of their own, such as " for 4 hours".
        let template = match (range, rule["fill"].as_str().is_some_and(|fill| fill.starts_with(' '))) {
            (true, true) => rule[form_of(want)].as_str().map(str::to_string),
            (true, false) => None,
            _ => template,
        };
        let words = rule["words"].as_str().map_or_else(|| plain(name), str::to_string);
        // "And nobody else is here" is what people say for 0.
        if let Some(none) = rule["none"].as_str().filter(|_| is_none(want)) {
            return Text::tapped(none, self.fact_tap(&here, name, want));
        }
        let template = template.unwrap_or_else(|| match form {
            "from" | "to" | "range" => {
                let other = self.w.s(&format!("facts/other/{form}"));
                format!("{} {other}", self.w.s("behind").replace("{words}", &words))
            }
            "fill" if range => self.w.s(&format!("facts/other/{}", form_of(want))).to_string(),
            "fill" => "{v}".to_string(),
            form => self.w.s(&format!("facts/other/{form}")).replace("{words}", &words),
        });
        self.ranged(&template, &here, name, want)
    }

    /// Fills `{v}`, `{n}`, `{a}`, `{b}` and `{time}` of a fact's words, each with the whole fact to tap.
    fn ranged(&self, template: &str, at: &str, name: &str, want: &Value) -> Text {
        let ends = want.as_array().filter(|_| form_of(want) != "is");
        let end = |n: usize| ends.map(|ends| ends[n].clone()).filter(|end| !end.is_null());
        let one = end(0).or(end(1)).unwrap_or_else(|| want.clone());
        let tap = self.fact_tap(at, name, want);
        // The hour from 9 to 10 is 9, so up to 9 is before 10.
        let up_to = |end: &Value| match end.as_f64().filter(|_| self.w.entry("facts")[name]["hours"] == true) {
            Some(hour) => self.value_words(name, &json!(hour + 1.0)),
            None => self.value_words(name, end),
        };
        let several = want.as_array().filter(|_| form_of(want) == "is" && template.contains("“{v}”"));
        phrase(template, None, &mut |slot| {
            if let Some(several) = several.filter(|_| slot == "v") {
                let each: Vec<String> = several.iter().map(|one| self.value_words(name, one)).collect();
                return Some(Text::tapped(&each.join(self.w.s("quoted_or")), tap.clone()));
            }
            let words = match slot {
                "v" => self.value_words(name, want),
                "n" if ends.is_some() && end(0).is_none() => up_to(&one),
                "n" => self.value_words(name, &one),
                "a" => self.value_words(name, &end(0)?),
                "b" => up_to(&end(1)?),
                "time" => self.w.time(one.as_f64()? * 60_000.0),
                _ => return None,
            };
            Some(Text::tapped(&words, tap.clone()))
        })
    }

    fn fact_tap(&self, at: &str, name: &str, want: &Value) -> Tap {
        let rule = &self.w.entry("facts")[name];
        // A blank is filled in where it is kept, so every place that uses it says the same.
        let only = want.as_str().and_then(|want| want.strip_prefix('{')?.strip_suffix('}'));
        if let Some((name, blank)) = only.and_then(|name| Some((name, self.row.get("blanks")?.get(name)?))) {
            return self.blank_tap(name, blank["kind"].as_str().unwrap_or("words"), blank);
        }
        let kind = if rule["clock"] == true {
            "time"
        } else if rule["calendar"] == true {
            "date"
        } else if rule["thing"] == true || rule["values"].is_array() {
            "choice"
        } else if want.is_number() || form_of(want) != "is" {
            "number"
        } else {
            "words"
        };
        let kind = if want.is_null() && kind == "number" { "words" } else { kind };
        if rule["thing"] == true {
            return self.choose(Tap::new(at, kind, want.clone()), self.all_things(want.as_str().unwrap_or_default()), |thing| self.thing(thing));
        }
        let values: Vec<Value> = values_of(rule).map(|(word, _)| match word {
            "true" => json!(true),
            "false" => json!(false),
            word => json!(word),
        }).collect();
        let now = values.iter().find(|one| is_same(&in_words(one), &in_words(want))).unwrap_or(want);
        let tap = self.as_said(Tap::new(at, kind, now.clone()), kind, want);
        if values.is_empty() { tap } else { self.choose_from(tap, values, |value| self.value_words(name, value)) }
    }

    /// All that a tap can become, and beside each the words a person reads for it.
    fn choose<S: AsRef<str>>(&self, tap: Tap, words: impl IntoIterator<Item = S>, said: impl Fn(&str) -> String) -> Tap {
        self.choose_from(tap, words.into_iter().map(|word| json!(word.as_ref())).collect(), |word| said(word.as_str().unwrap_or_default()))
    }

    fn choose_from(&self, tap: Tap, values: Vec<Value>, said: impl Fn(&Value) -> String) -> Tap {
        let names: Vec<String> = values.iter().map(|value| capital(said(value).trim())).collect();
        tap.and("choices", Value::Array(values)).and("names", json!(names))
    }

    /// The blank a value stands for, such as `{whose}`.
    fn blank(&self, value: &Value) -> Option<&'a Value> {
        self.row.get("blanks")?.get(value.as_str()?.strip_prefix('{')?.strip_suffix('}')?)
    }

    /// What a value is now, with the start of the blank it stands for.
    fn now<'v>(&self, value: &'v Value) -> &'v Value where 'a: 'v {
        self.blank(value).map_or(value, |blank| &blank["start"])
    }

    /// Whoever it is about, when it waits for one other person only.
    fn whom(&self) -> Option<&'a str> {
        let [trigger] = self.row.get("when")?.as_array()?.as_slice() else { return None };
        self.now(&trigger["if"]["name"]).as_str().filter(|who| *who != ME && !who.is_empty() && !who.contains('{'))
    }

    fn value_words(&self, name: &str, value: &Value) -> String {
        let rule = &self.w.entry("facts")[name];
        if let Value::Array(several) = value {
            let each: Vec<String> = several.iter().map(|one| self.value_words(name, one)).collect();
            return self.w.join(&each, "or");
        }
        let kind = [("clock", "time"), ("calendar", "date")].into_iter().find(|(is, _)| rule[*is] == true).map(|(_, kind)| kind);
        // A blank that has a time, a date or a person already is said as that.
        if let Some(blank) = self.blank(value).filter(|blank| kind.is_some() || blank["kind"] == "person") {
            return match (&blank["start"], kind) {
                (Value::String(who), None) => who.clone(),
                (start, kind) => self.blank_words(kind.unwrap_or("person"), start, false),
            };
        }
        if rule["thing"] == true {
            return self.thing(value.as_str().unwrap_or_default());
        }
        let raw = in_words(value);
        if let Some((_, said)) = values_of(rule).find(|(word, _)| is_same(word, &raw)) {
            return said.into();
        }
        match value {
            Value::Number(_) if rule["money"] == true => self.w.with("money", &[("n", &raw)]),
            Value::Number(hour) if rule["hours"] == true => self.w.clock(&format!("{:.0}:00", hour.as_f64().unwrap_or_default().rem_euclid(24.0))),
            Value::String(at) if kind.is_some() => self.w.when(kind.unwrap_or_default(), &self.slots(at)),
            Value::Number(share) if rule["share"] == true => format!("{:.0}", share.as_f64().unwrap_or_default() * 100.0),
            _ if rule["capital"] == true => capital(&raw),
            _ => self.slots(&raw),
        }
    }

    // ---- who and where

    fn place_of_row(&self) -> &'a str {
        self.row.get("where").and_then(Value::as_str).unwrap_or("screen")
    }

    /// "for a friend I pick" and "on their cursor": what the whole row is about, said once, beside the first thing.
    fn for_whom(&self) -> (Text, Text) {
        let mut out = Text::default();
        let who = self.row.get("who").and_then(Value::as_str).unwrap_or("me");
        let template = self.w.entry("who")[who].as_str().unwrap_or_else(|| self.w.s("who/group"));
        if !template.is_empty() {
            let tap = self.choose(Tap::new("who", "who", who), self.w.data.list("who"), |who| self.w.s(&format!("who_to_pick/{who}")).to_string());
            let people = self.people();
            out.push(phrase(template, Some(&tap), &mut |name| match name {
                "people" => people.clone(),
                "x" => Some(Text::tapped(&plain(who), tap.clone())),
                _ => None,
            }));
        }
        let place = self.place_of_row();
        // The whole screen goes without saying when nothing is drawn. What is set isn't anywhere.
        let mut drawn = false;
        check::every_step(self.row, &mut |step| drawn |= steps::is_drawn(step));
        let said = place != "screen" || drawn && needs::does(self.w.data, &Value::Object(self.row.clone())).draws;
        (out, if said { self.place("where", place) } else { Text::default() })
    }

    fn people(&self) -> Option<Text> {
        let people = self.row.get("people")?;
        let (fewest, most) = (people[0].as_u64()?, people[1].as_u64()?);
        let path = match (fewest, most) {
            (1, 1) => "people/one",
            (a, b) if a == b => "people/same",
            _ => "people/range",
        };
        let words = self.w.with(path, &[("n", &fewest.to_string()), ("a", &fewest.to_string()), ("b", &most.to_string())]);
        let (least, top) = self.w.data.range("people");
        Some(Text::tapped(&words, Tap::new("people", "how-many", people.clone()).and("least", json!(least)).and("most", json!(top))))
    }

    fn place(&self, at: &str, place: &str) -> Text {
        let row = self.w.data.row("places", place);
        let who = self.row.get("who").and_then(Value::as_str).unwrap_or("me");
        let own = self.w.own("places", &format!("{place}@{who}")).or_else(|| self.w.own("places", place));
        let words = own.map(str::to_string).or_else(|| row?["words"].as_str().map(str::to_lowercase));
        let words = words.unwrap_or_else(|| plain(place)).replace("{whose}", self.whose());
        Text::tapped(&words, Tap::new(at, "place", place))
    }

    /// "my", "their": whose screen and whose cursor this is about.
    fn whose(&self) -> &'a str {
        let who = self.row.get("who").and_then(Value::as_str).unwrap_or("me");
        self.w.entry("whose")[who].as_str().unwrap_or_else(|| self.w.s("whose/group"))
    }

    // ---- things

    /// What a thing is called by those who speak of it: "the boss", "it", "their own paddle".
    fn thing(&self, name: &str) -> String {
        if let Some(said) = self.w.entry("things")[name].as_str() {
            return said.replace("{whose}", self.whose());
        }
        if name == "{name}" {
            return self.w.s("own_alone").into();
        }
        // "{gift}" and "picture:{gift}" are what the blank holds.
        let bare = name.split_once(':').map_or(name, |(_, id)| id);
        if let Some(fact) = bare.strip_prefix('{').and_then(|name| name.strip_suffix('}')).filter(|name| !name.contains(['{', '}'])) {
            return self.name_words(fact);
        }
        if let Some(rest) = name.strip_prefix("{name}-") {
            return self.w.with("own", &[("x", &plain(rest))]);
        }
        if let Some((kind, id)) = name.split_once(':') {
            // An emoji says itself: "☕ touches ❄️".
            if !id.is_ascii() {
                return id.to_string();
            }
            let noun = match self.w.own(&format!("{kind}s"), id) {
                Some(own) => {
                    // "the dark, with the pointer as a torch" is "the dark" once it has been met.
                    let one = own.split('|').next().unwrap_or(own).split(self.w.s("comma")).next().unwrap_or(own);
                    if one.starts_with(&self.w.with("the", &[("x", "")])) {
                        return one.to_string();
                    }
                    self.w.without_article(one).unwrap_or(one).to_string()
                }
                None => self.slots(&plain(id)),
            };
            return self.w.with("the", &[("x", &noun)]);
        }
        self.w.with("the", &[("x", &self.slots(&plain(name)))])
    }

    /// What a word for a thing can become: all that is seen, and what it is `now`. Of two that are called the same, only one
    /// is offered: the one it is now, or else the first.
    fn all_things(&self, now: &str) -> Vec<String> {
        let mut things: Vec<String> = Vec::new();
        let mut offer = |thing: String| match things.iter().position(|other| self.thing(other) == self.thing(&thing)) {
            Some(at) if thing == now => things[at] = thing,
            None => things.push(thing),
            _ => {}
        };
        check::every_step(self.row, &mut |step| {
            if self.is_seen(step) {
                offer(thing_of(step));
            }
        });
        ["window", "edge", now].into_iter().filter(|thing| !thing.is_empty()).for_each(|thing| offer(thing.to_string()));
        things
    }

    fn is_seen(&self, step: &Row) -> bool {
        let Some(play) = step.get("play").and_then(Value::as_str) else {
            return step.contains_key("text") && !step.get("with").is_some_and(|with| with["voice"].is_string());
        };
        let blank = play.strip_prefix('{').and_then(|name| name.strip_suffix('}')).and_then(|name| self.row.get("blanks")?.get(name)?["kind"].as_str());
        !matches!(blank.or(play.split(':').next()), Some("sound" | "song" | "tap" | "moment"))
    }

    // ---- words a person wrote

    /// Names in curly brackets as a person would say them: "Thank you, ‹their name›".
    fn slots(&self, text: &str) -> String {
        let (mut out, mut rest) = (String::new(), text);
        while let Some((before, after)) = rest.split_once('{') {
            let Some((name, after)) = after.split_once('}') else { break };
            out.push_str(before);
            match self.start_of_box(name.trim()) {
                Some(number) => out.push_str(&number),
                None => out.push_str(&self.w.with("slot", &[("x", &self.name_words(name.trim()))])),
            }
            rest = after;
        }
        out.push_str(rest);
        out
    }

    /// The row's own blanks and boxes come first: a row may call one of its blanks "what".
    fn name_words(&self, name: &str) -> String {
        let known = || self.w.entry("names")[name].as_str().map(str::to_string);
        if let Some(blank) = self.row.get("blanks").and_then(|blanks| blanks.get(name)) {
            let kind = blank["kind"].as_str().unwrap_or("words");
            return match &blank["start"] {
                Value::Null => known().unwrap_or_else(|| self.blank_words(kind, &Value::Null, false)),
                Value::String(start) if start.split_once(':').is_none_or(|(kind, _)| !self.w.data.is_one_of("play", kind)) => {
                    self.w.when(kind, start)
                }
                start => self.blank_words(kind, start, false),
            };
        }
        if self.row.get("count").is_some_and(|boxes| boxes.get(name).is_some()) {
            return plain(name);
        }
        known().unwrap_or_else(|| plain(name))
    }

    /// The number a box starts with, when that says more than its name: "20 health left".
    fn start_of_box(&self, name: &str) -> Option<String> {
        let start = &self.row.get("count")?.get(name)?["start"];
        let number = match start.as_str().and_then(|start| start.strip_prefix('{')?.strip_suffix('}')) {
            Some(blank) => &self.row.get("blanks")?.get(blank)?["start"],
            None => start,
        };
        number.as_f64().filter(|number| *number > 0.0).map(|_| in_words(number))
    }

    /// Shown or spoken words. A text that is only a name is said as what it stands for.
    fn written(&self, at: &str, text: &str, quoted: bool) -> Text {
        let only = text.strip_prefix('{').and_then(|text| text.strip_suffix('}')).filter(|name| !name.contains(['{', '}']));
        let shown = self.slots(text);
        let tap = Tap::new(at, "words", text).and("shows", json!(shown));
        // “A cake for Maya”. In a moment for several, a name in a step is each one's own.
        let who = self.whom().filter(|_| at == "words" || self.row.get("who").is_none_or(|who| who != "together"));
        let shown = who.filter(|_| text.contains("{name}")).map_or(shown, |who| self.slots(&text.replace("{name}", who)));
        // Spaces that line words up on a scoreboard are one space in a sentence.
        let shown = shown.split_whitespace().collect::<Vec<_>>().join(" ");
        if let Some(name) = only {
            // A box on its own needs to say what it counts.
            let boxed = self.row.get("count").is_some_and(|boxes| boxes.get(name).is_some());
            let words = if boxed { self.w.with("count/box", &[("x", &plain(name))]) } else { self.name_words(name) };
            return Text::tapped(&words, tap);
        }
        let mut out = Text::default();
        if quoted {
            let template = self.w.s("name_quoted");
            out.push(phrase(template, None, &mut |slot| (slot == "x").then(|| Text::tapped(&shown, tap.clone()))));
        } else {
            out.tap(&shown, tap);
        }
        out
    }

    /// A tap on a number, with the ends its rule gives it.
    fn number(&self, at: String, kind: &str, value: Value, limit: &str) -> Tap {
        let (least, most) = self.w.data.range(limit);
        Tap::new(at, kind, value).and("least", json!(least)).and("most", json!(most))
    }
}

/// The rows of a list, each with its place.
fn list_at<'r>(at: &str, list: Option<&'r Value>) -> Vec<(String, &'r Row)> {
    let list = list.and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    list.iter().enumerate().filter_map(|(n, one)| Some((format!("{at}.{n}"), one.as_object()?))).collect()
}

/// What a fact can be and how it is said, in the order people know: the days from Monday on.
fn values_of(rule: &Value) -> impl Iterator<Item = (&str, &str)> {
    rule["values"].as_array().into_iter().flatten().filter_map(|pair| Some((pair[0].as_str()?, pair[1].as_str()?)))
}

/// "Sunday" and "sunday" are one word.
fn is_same(one: &str, other: &str) -> bool {
    one.to_lowercase() == other.to_lowercase()
}

/// 0, or at most 0.
fn is_none(want: &Value) -> bool {
    want.as_array().and_then(|ends| ends.get(1)).unwrap_or(want).as_f64() == Some(0.0)
}

/// How a fact is wanted: one value, or a range from, to or between. An end may be a blank, such as `["{least}", null]`.
fn form_of(want: &Value) -> &'static str {
    let is_blank = |end: &Value| end.as_str().is_some_and(|end| end.starts_with('{') && end.ends_with('}'));
    // Two blanks and nothing else may as well be two words.
    let ends = want.as_array().filter(|ends| ends.len() == 2 && ends.iter().all(|end| end.is_number() || end.is_null() || is_blank(end)) && !ends.iter().all(is_blank));
    match ends.map(|ends| (!ends[0].is_null(), !ends[1].is_null())) {
        Some((true, false)) => "from",
        Some((false, true)) => "to",
        Some((true, true)) => "range",
        _ => "is",
    }
}

#[cfg(test)]
mod tests;
