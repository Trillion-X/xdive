//! One step as a clause, and the steps of a list as one breath.

use serde_json::{json, Value};

use crate::check::{is_for_each, names_in, ACTS};
use crate::data::{choices, Row, ME};
use crate::fill::in_words;

use super::text::{phrase, Tap, Text};
use super::words::plain;
use super::{form_of, is_none, list_at, Teller};

/// A thing with its place in the row.
type Step<'r> = (String, &'r Row);

impl Teller<'_> {
    /// The steps of one list: what is seen first, bookkeeping last, each sound beside what it sounds with.
    /// `who` and `place` are of the whole row, and are said once, with the first thing that is seen.
    pub(super) fn do_list(&self, at: &str, list: Option<&Value>, who: Text, place: Text) -> Text {
        let mut steps = list_at(at, list);
        steps.sort_by_key(|(_, step)| if step.contains_key("count") { 1 } else if step.contains_key("tell") { 2 } else { 0 });
        let begins = |step: &Row| step.get("at").and_then(Value::as_u64).unwrap_or(0);
        let hosts: Vec<Option<usize>> = steps.iter().map(|(_, sound)| {
            if !is_a_sound_beside(sound) {
                return None;
            }
            steps.iter().position(|(_, host)| can_carry_a_sound(host) && begins(host) == begins(sound))
        }).collect();
        // The first thing that is seen carries them. A place it already has of its own is not argued with.
        let drawn = |n: &usize| hosts[*n].is_none() && is_drawn(steps[*n].1);
        let first = (0..steps.len()).find(drawn).or_else(|| hosts.iter().position(Option::is_none));
        let mut beside = who;
        let own = |step: &Row| step.contains_key("where") || step.get("with").is_some_and(|with| with.get("place").is_some());
        let named_twice = |step: &Row| step.get("change").is_some_and(|thing| self.row.get("where") == Some(thing));
        let whole_screen = self.row.get("where").is_none_or(|place| place == "screen");
        if !first.is_some_and(|n| named_twice(steps[n].1) || (whole_screen && own(steps[n].1))) {
            beside.add(self.w.s("comma"), place);
        }
        let mut clauses = Vec::new();
        let mut when = None;
        for (n, (at, step)) in steps.iter().enumerate() {
            if hosts[n].is_some() {
                continue;
            }
            let sounds: Vec<Step> = steps.iter().zip(&hosts).filter(|(_, host)| **host == Some(n)).map(|((at, step), _)| (at.clone(), *step)).collect();
            let beside = if first == Some(n) { std::mem::take(&mut beside) } else { Text::default() };
            let same_time = when.replace(begins(step)) == Some(begins(step)) && !step.contains_key("every");
            clauses.push(self.step_at(at, step, sounds, beside, same_time));
        }
        clauses.retain(|clause| !clause.is_empty());
        if self.brief {
            clauses = self.counted(clauses);
        }
        // Clauses with commas of their own need something stronger between them.
        let long = at == "do" && clauses.iter().any(|clause| clause.words().contains(self.w.s("comma")));
        let (between, last) = if long { ("semicolon", "then_long") } else { ("comma", "then") };
        let mut out = Text::joined(clauses, self.w.s(between), self.w.s(last));
        out.add(self.w.s("comma"), beside);
        out
    }

    /// "make the word glow, three times" instead of the same words three times over.
    fn counted(&self, clauses: Vec<Text>) -> Vec<Text> {
        let mut out: Vec<(Text, usize)> = Vec::new();
        for clause in clauses {
            match out.last_mut() {
                Some((last, times)) if last.words() == clause.words() => *times += 1,
                _ => out.push((clause, 1)),
            }
        }
        out.into_iter().map(|(mut clause, times)| {
            if times > 1 {
                let form = if times == 2 { "how/times/two" } else { "how/times/many" };
                clause.plain(self.w.s("comma"));
                clause.plain(&self.w.with(form, &[("n", &times.to_string())]));
            }
            clause
        }).collect()
    }

    pub(super) fn step(&self, at: &str, step: &Row, sounds: Vec<Step>, beside: Text) -> Text {
        self.step_at(at, step, sounds, beside, false)
    }

    fn step_at(&self, at: &str, step: &Row, sounds: Vec<Step>, beside: Text, same_time: bool) -> Text {
        let mut out = if same_time { Text::default() } else { self.timing(at, step) };
        let act = ACTS.into_iter().find(|act| step.contains_key(*act)).unwrap_or_default();
        let value = step.get(act).unwrap_or(&Value::Null);
        let here = format!("{at}.{act}");
        let body = match act {
            "play" => self.play(at, step, value.as_str().unwrap_or_default()),
            "text" => self.text(at, step, value.as_str().unwrap_or_default()),
            "change" => self.change(at, step, value.as_str().unwrap_or_default()),
            "stop" => {
                let thing = self.thing_tap(&here, value.as_str().unwrap_or_default());
                phrase(self.w.s("remove"), None, &mut |slot| (slot == "thing").then(|| thing.clone()))
            }
            "count" => self.count(&here, value),
            "set" => self.set(&here, value),
            "pick" => self.pick(at, step),
            "tell" => self.tell(&here, value.as_str().unwrap_or_default()),
            _ => return Text::default(),
        };
        if body.is_empty() {
            return body;
        }
        out.push(body);
        if !matches!(act, "play" | "text") {
            out.add(self.w.s("comma"), self.sounds(sounds.clone()));
            out.add(self.w.s("comma"), beside);
            return out;
        }
        self.settings(&mut out, at, step, sounds, beside);
        out
    }

    /// "Every 15 minutes, " or "a moment later ".
    fn timing(&self, at: &str, step: &Row) -> Text {
        let mut out = Text::default();
        if let Some(every) = step.get("every").and_then(Value::as_f64) {
            let time = Text::tapped(&self.w.how_often(every), self.number(format!("{at}.every"), "how-often", step["every"].clone(), "every"));
            out.push(phrase(self.w.s("every"), None, &mut |slot| (slot == "time").then(|| time.clone())));
            out.plain(self.w.s("comma"));
        }
        let begins = step.get("at").and_then(Value::as_f64).unwrap_or(0.0);
        if !self.brief && begins >= self.w.entry("now_under").as_f64().unwrap_or(600.0) {
            let tap = self.number(format!("{at}.at"), "how-long", step["at"].clone(), "at");
            if begins < self.w.entry("soon_under").as_f64().unwrap_or(1500.0) {
                out.tap(self.w.s("soon"), tap);
            } else {
                let time = Text::tapped(&self.w.time(begins), tap);
                out.push(phrase(self.w.s("after"), None, &mut |slot| (slot == "time").then(|| time.clone())));
            }
            out.plain(" ");
        }
        out
    }

    // ---- what is played

    fn play(&self, at: &str, step: &Row, play: &str) -> Text {
        let (kind, noun) = self.noun(at, step, play);
        let with = |name: &str| step.get("with").and_then(|with| with.get(name));
        match kind.as_str() {
            "sound" | "song" => return phrase(self.w.s("with_alone"), None, &mut |slot| (slot == "sounds").then(|| noun.clone())),
            "tap" => return noun,
            _ => {}
        }
        // A force says its own verb: "rain …", "send … walking".
        let force = with("force").and_then(Value::as_str).filter(|force| *force != "still" && kind != "moment");
        let template = force.map(|force| {
            let own = self.w.own("forces", force).map(str::to_string);
            own.unwrap_or_else(|| self.w.s("force_other").replace("{x}", &self.w.plain_of("forces", force)))
        });
        let tap = force.map(|force| Tap::new(format!("{at}.with.force"), "force", force));
        let template = template.unwrap_or_else(|| self.w.s(if kind == "moment" { "play" } else { "show" }).to_string());
        phrase(&template, tap.as_ref(), &mut |slot| (slot == "it").then(|| noun.clone()))
    }

    /// The kind of a thing and its name in words: "gold coins", tapped, and where the choice is kept.
    fn noun(&self, at: &str, step: &Row, play: &str) -> (String, Text) {
        let many = step.get("with").map(|with| &with["many"]).is_some_and(|many| many.is_string() || many.as_f64() > Some(1.0));
        let here = format!("{at}.play");
        let only = play.strip_prefix('{').and_then(|name| name.strip_suffix('}')).filter(|name| !name.contains(['{', '}']));
        if let Some((name, blank)) = only.and_then(|name| Some((name, self.row.get("blanks")?.get(name)?))) {
            let kind = blank["kind"].as_str().unwrap_or("picture");
            let start = blank["start"].as_str();
            let words = match start.and_then(|start| start.split_once(':')) {
                Some((kind, id)) => self.w.noun(kind, id, many),
                None => self.w.entry("picked_blank")[kind].as_str().unwrap_or_else(|| self.w.s("picked_blank/other")).to_string(),
            };
            return (kind.to_string(), Text::tapped(&words, self.blank_tap(name, kind, blank)));
        }
        let (kind, id) = play.split_once(':').unwrap_or(("picture", play));
        let words = if only.is_some() {
            self.slots(play)
        } else if !names_in(id).is_empty() {
            self.w.article(self.w.s("its_own"), self.w.entry("kinds")[kind].as_str().unwrap_or(kind))
        } else if kind == "tap" {
            self.w.s(&format!("tap_{id}")).to_string()
        } else {
            self.w.noun(kind, id, many)
        };
        let mut tap = Tap::new(here, kind, play);
        if kind == "tap" {
            let taps: Vec<String> = self.w.data.list("play.tap").iter().map(|tap| format!("tap:{tap}")).collect();
            tap = self.choose(tap, taps, |tap| self.w.s(&tap.replace(':', "_")).to_string());
        }
        (kind.to_string(), Text::tapped(&words, tap))
    }

    /// Everything about how it is done, in the order a person cares.
    fn settings(&self, out: &mut Text, at: &str, step: &Row, sounds: Vec<Step>, beside: Text) {
        let comma = self.w.s("comma");
        let empty = Row::new();
        let with = step.get("with").and_then(Value::as_object).unwrap_or(&empty);
        let here = |name: &str| format!("{at}.with.{name}");
        let heard = step.get("play").and_then(Value::as_str).is_some_and(|play| play.starts_with("sound:") || play.starts_with("song:"));
        // An effect such as one crack has strokes of its own to count, which is nobody's business here.
        let one_effect = step.get("play").and_then(Value::as_str).and_then(|play| play.strip_prefix("effect:"));
        let one_effect = one_effect.and_then(|name| self.w.own("effects", name)).is_some_and(|own| self.w.without_article(own).is_some());
        if let Some(many) = with.get("many").filter(|_| !one_effect) {
            let words = match many {
                // Some names have words of their own: "one for every dollar".
                Value::String(name) => match self.w.entry("as_many")[name.trim_matches(['{', '}'])].as_str() {
                    Some(own) => own.to_string(),
                    None => self.w.with("as_many/other", &[("x", self.slots(name).trim_matches(['‹', '›']))]),
                },
                many => match many.as_f64().filter(|many| *many > 1.0) {
                    Some(many) => self.w.band("many", many).replace("{n}", &in_words(&json!(many))),
                    None => String::new(),
                },
            };
            self.say_setting(out, &words, self.number(here("many"), "how-many", many.clone(), "with.many"));
        }
        for (name, value) in self.w.data.in_order("limits", "with.", step.get("with")) {
            if self.brief && matches!(name.as_str(), "size" | "depth" | "speed" | "style" | "loud" | "place") {
                continue;
            }
            let (words, tap) = match name.as_str() {
                "size" => match value.as_f64() {
                    Some(size) => (self.w.band("size", size).to_string(), self.number(here(name), "how-big", value.clone(), "with.size")),
                    None => continue,
                },
                "material" | "colour" | "style" | "look" | "voice" => (self.quality(name, value), Tap::new(here(name), name.as_str(), value.clone())),
                // A video at no speed waits for a tap.
                "speed" if value.as_f64() == Some(0.0) && self.noun(at, step, step.get("play").and_then(Value::as_str).unwrap_or_default()).0 == "video" => {
                    (self.w.s("paused").to_string(), self.number(here(name), "number", value.clone(), "with.speed"))
                }
                "depth" | "speed" => match value.as_f64() {
                    Some(number) if name != "speed" || number != 1.0 => {
                        (self.w.band(name, number).to_string(), self.number(here(name), "number", value.clone(), &format!("with.{name}")))
                    }
                    _ => continue,
                },
                "cut" => match crate::part::cut(step.get("with")) {
                    Some(part) => (self.w.part(part), Tap::new(here(name), "part", value.clone()).and("of", step.get("play").cloned().unwrap_or_default())),
                    None => continue,
                },
                "loud" => match value.as_f64().filter(|loud| *loud < 1.0) {
                    Some(loud) => (self.w.band("loud", loud).to_string(), self.number(here(name), "how-loud", value.clone(), "with.loud")),
                    None => continue,
                },
                "place" => {
                    let (spots, boxes) = (self.w.data.list("with.place"), &self.w.data.limit("with.place")["boxes"]);
                    let tap = Tap::new(here(name), "place", value.clone()).and("boxes", spots.iter().map(|spot| boxes[*spot].clone()).collect());
                    (self.spot(value), self.choose(tap, spots, |place| self.spot(&json!(place))))
                }
                _ => continue,
            };
            self.say_setting(out, &words, tap);
        }
        for (field, template) in [("move", "arriving"), ("leave", "leaving")].into_iter().filter(|_| !self.brief) {
            let Some(motion) = step.get(field).and_then(Value::as_str) else { continue };
            let coming = self.w.own("motions_in", motion).filter(|_| field == "move");
            let known = coming.or_else(|| self.w.own("motions", motion)).map(str::to_string);
            let words = known.unwrap_or_else(|| self.w.with("motion_other", &[("x", &plain(motion))]));
            self.say_setting(out, &self.w.with(template, &[("x", &words)]), Tap::new(format!("{at}.{field}"), "move", motion));
        }
        out.add(comma, self.sounds(sounds));
        match step.get("for") {
            Some(Value::Number(ms)) => {
                let tap = self.number(format!("{at}.for"), "how-long", step["for"].clone(), "for");
                let time = Text::tapped(&self.w.time(ms.as_f64().unwrap_or_default()), tap);
                out.add(comma, phrase(self.w.s("for"), None, &mut |slot| (slot == "time").then(|| time.clone())));
            }
            // What is done again and again stays as a matter of course.
            Some(_) if !step.contains_key("every") && !step.contains_key("leave") && !self.brief => {
                let template = if heard { "stay" } else { "stays" };
                out.add(comma, Text::tapped(self.w.s(template), self.number(format!("{at}.for"), "how-long", json!("stay"), "for")));
            }
            _ => {}
        }
        if let Some(place) = step.get("where").and_then(Value::as_str) {
            out.add(comma, self.place(&format!("{at}.where"), place));
        }
        out.add(comma, beside);
    }

    fn say_setting(&self, out: &mut Text, words: &str, tap: Tap) {
        out.add(self.w.s("comma"), Text::tapped(words, tap));
    }

    /// "made of gold", "in blue", "as claymation".
    fn quality(&self, name: &str, value: &Value) -> String {
        let id = value.as_str().unwrap_or_default();
        if !names_in(id).is_empty() {
            return self.slots(id);
        }
        match name {
            "material" => self.w.article(self.w.s("made_of"), &self.w.plain_of("materials", id)),
            "colour" => self.w.with("in_colour", &[("x", &self.w.colour(id))]),
            "voice" => self.w.article(self.w.s("voice"), &plain(id)),
            table => {
                let table = format!("{table}s");
                let row = self.w.data.row(&table, id);
                let own = self.w.own(&table, id).map(str::to_string);
                own.or_else(|| row?["words"].as_str().map(str::to_lowercase)).unwrap_or_else(|| plain(id))
            }
        }
    }

    fn spot(&self, value: &Value) -> String {
        match value.as_str() {
            Some(word) => match self.w.entry("place")[word].as_str() {
                Some(said) => said.to_string(),
                None => self.w.with("at_thing", &[("x", &self.thing(word))]),
            },
            None => self.w.entry("place")[region(value).as_str()].as_str().unwrap_or_else(|| self.w.s("place/spot")).to_string(),
        }
    }

    /// "with a ka-ching".
    fn sounds(&self, sounds: Vec<Step>) -> Text {
        if sounds.is_empty() {
            return Text::default();
        }
        let each: Vec<Text> = sounds.into_iter().map(|(at, step)| {
            let (_, mut noun) = self.noun(&at, step, step.get("play").and_then(Value::as_str).unwrap_or_default());
            if let Some(loud) = step.get("with").and_then(|with| with["loud"].as_f64()).filter(|loud| *loud < 1.0 && !self.brief) {
                let tap = self.number(format!("{at}.with.loud"), "how-loud", step["with"]["loud"].clone(), "with.loud");
                noun.add(self.w.s("comma"), Text::tapped(self.w.band("loud", loud), tap));
            }
            noun
        }).collect();
        let all = Text::joined(each, self.w.s("comma"), self.w.s("and"));
        phrase(self.w.s("with"), None, &mut |slot| (slot == "sounds").then(|| all.clone()))
    }

    // ---- words

    fn text(&self, at: &str, step: &Row, text: &str) -> Text {
        let spoken = step.get("with").is_some_and(|with| with["voice"].is_string());
        let shown = self.written(&format!("{at}.text"), text, true);
        phrase(self.w.s(if spoken { "say" } else { "show_words" }), None, &mut |slot| (slot == "text").then(|| shown.clone()))
    }

    // ---- what is changed

    fn thing_tap(&self, at: &str, name: &str) -> Text {
        let tap = self.choose(Tap::new(at, "choice", name), self.all_things(name), |thing| self.thing(thing));
        Text::tapped(&self.thing(name), tap)
    }

    fn change(&self, at: &str, step: &Row, name: &str) -> Text {
        let thing = self.thing_tap(&format!("{at}.change"), name);
        let named = std::cell::Cell::new(false);
        // The thing is named once. After that it is "it".
        let say = |template: &str, tap: Option<Tap>, x: &str| {
            let piece = tap.map_or_else(|| Text::of(x), |tap| Text::tapped(x, tap));
            phrase(template, None, &mut |slot| match slot {
                "thing" if !named.replace(true) => Some(thing.clone()),
                "thing" => Some(Text::of(self.w.s("things/it"))),
                "x" | "n" => Some(piece.clone()),
                _ => None,
            })
        };
        let mut parts = Vec::new();
        if let Some(motion) = step.get("move").and_then(Value::as_str) {
            let words = self.w.own("motions", motion).map(str::to_string).unwrap_or_else(|| plain(motion));
            let on_the_spot = self.w.data.row("motions", motion).is_none_or(|row| row["for"] == "do");
            parts.push(say(self.w.s(if on_the_spot { "change/move" } else { "change/enter" }), Some(Tap::new(format!("{at}.move"), "move", motion)), &words));
        }
        for (name, value) in self.w.data.in_order("limits", "with.", step.get("with")) {
            let here = format!("{at}.with.{name}");
            let text = value.as_str().unwrap_or_default();
            let number = value.as_f64().or_else(|| text.parse().ok());
            let (up, down) = (text.starts_with('+'), text.starts_with('-'));
            let size = in_words(&json!(number.unwrap_or_default().abs()));
            parts.push(match name.as_str() {
                "many" => {
                    let form = if up { "change/more" } else if down { "change/fewer" } else { "change/many" };
                    say(self.w.s(form), Some(self.number(here, "how-many", value.clone(), "with.many")), &size)
                }
                "size" => {
                    let words = number.map(|n| self.w.band("size", n)).filter(|words| !words.is_empty()).unwrap_or_else(|| self.w.s("size_usual"));
                    say(self.w.s("change/size"), Some(self.number(here, "how-big", value.clone(), "with.size")), words)
                }
                "speed" => {
                    let tap = self.number(here, "number", value.clone(), "with.speed");
                    let words = self.w.band("speed", number.unwrap_or(1.0));
                    let form = if up { "change/faster" } else if down { "change/slower" } else if words.is_empty() { "change/speed" } else { "change/speed_word" };
                    if form == "change/speed_word" {
                        say(self.w.s(form), Some(tap), words)
                    } else {
                        Text::tapped(&say(self.w.s(form), None, "").words(), tap)
                    }
                }
                "loud" => {
                    let form = if up || number.is_some_and(|n| n > 0.6 && !down) { "change/louder" } else { "change/quieter" };
                    Text::tapped(&say(self.w.s(form), None, "").words(), self.number(here, "how-loud", value.clone(), "with.loud"))
                }
                "force" => {
                    let own = self.w.own("forces", text).map(str::to_string);
                    let template = own.unwrap_or_else(|| self.w.s("force_other").replace("{x}", &plain(text))).replace("{it}", "{thing}");
                    let tap = Tap::new(here, "force", text);
                    phrase(&template, Some(&tap), &mut |slot| {
                        (slot == "thing").then(|| if named.replace(true) { Text::of(self.w.s("things/it")) } else { thing.clone() })
                    })
                }
                "place" => {
                    let to = if value.is_array() { region(value) } else { text.to_string() };
                    let words = self.w.entry("move_to")[to.as_str()].as_str().map_or_else(|| self.spot(value), str::to_string);
                    say(self.w.s("change/place"), Some(Tap::new(here, "place", value.clone())), &words)
                }
                "material" => say(self.w.s("change/material"), Some(Tap::new(here, "material", text)), &self.w.plain_of("materials", text)),
                "colour" => say(self.w.s("change/colour"), Some(Tap::new(here, "colour", text)), &self.w.colour(text)),
                "style" | "look" => say(self.w.s(&format!("change/{name}")), Some(Tap::new(here, name.as_str(), text)), &self.quality(name, value)),
                _ => continue,
            });
        }
        if let Some(words) = step.get("text").and_then(Value::as_str) {
            parts.push(say(self.w.s("change/text"), Some(Tap::new(format!("{at}.text"), "words", words)), &self.slots(words)));
        }
        if parts.is_empty() {
            let kept = step.contains_key("for");
            parts.push(say(self.w.s(if kept { "change/stays" } else { "change/other" }), None, ""));
        }
        Text::joined(parts, self.w.s("comma"), self.w.s("and"))
    }

    // ---- numbers, settings, choices and telling

    fn count(&self, at: &str, value: &Value) -> Text {
        let each = value.as_object().into_iter().flatten().map(|(name, by)| {
            let text = by.as_str().unwrap_or_default().trim();
            let (form, amount) = match (text.strip_prefix('+'), text.strip_prefix('-'), by.as_f64().or_else(|| text.parse().ok())) {
                (Some(more), ..) => ("count/add", more.to_string()),
                (_, Some(less), _) => ("count/take", less.to_string()),
                (_, _, Some(0.0)) => ("count/zero", String::new()),
                (_, _, Some(number)) => ("count/set", in_words(&json!(number))),
                _ => ("count/set", text.to_string()),
            };
            let amount = self.slots(&amount);
            // "Add {amount}" is "add the amount", without the marks of a slot.
            let amount = amount.trim_matches(['‹', '›']).to_string();
            let box_words = self.w.with("count/box", &[("x", &plain(name))]);
            let tap = Tap::new(format!("{at}.{name}"), "how-many", by.clone());
            if amount.is_empty() {
                return Text::tapped(&self.w.with(form, &[("box", &box_words)]), tap);
            }
            let amount = Text::tapped(&amount, tap);
            phrase(self.w.s(form), None, &mut |slot| match slot {
                "n" => Some(amount.clone()),
                "box" => Some(Text::of(&box_words)),
                _ => None,
            })
        }).collect();
        Text::joined(each, self.w.s("comma"), self.w.s("and"))
    }

    fn set(&self, at: &str, value: &Value) -> Text {
        let each = self.w.data.in_order("settings", "", Some(value)).into_iter().flat_map(|(name, value)| {
            let here = format!("{at}.{name}");
            let rule = self.w.data.row("settings", name).unwrap_or(&Value::Null);
            match value.as_object().filter(|_| is_for_each(rule, value)) {
                Some(each) => self.set_for_each(&here, name, each),
                None => vec![self.set_one(&here, name, value, None)],
            }
        }).collect();
        Text::joined(each, self.w.s("comma"), self.w.s("and"))
    }

    /// One value for each name or group: "show Juno’s cursor and hide everybody else’s cursor". Everybody else comes last.
    fn set_for_each(&self, here: &str, name: &str, each: &Row) -> Vec<Text> {
        let mut each: Vec<(&String, &Value)> = each.iter().collect();
        each.sort_by_key(|(who, _)| who.as_str() == "all");
        let alone = each.len() == 1;
        each.into_iter().map(|(who, value)| {
            let blank = who.strip_prefix('{').and_then(|who| who.strip_suffix('}')).and_then(|name| Some((name, self.row.get("blanks")?.get(name)?)));
            let words = match who.split_once(':') {
                _ if blank.is_some() => blank.and_then(|(_, blank)| blank["start"].as_str()).filter(|who| !who.is_empty()).unwrap_or(self.w.s("somebody")).to_string(),
                _ if who == "all" => self.w.s(if alone { "everybody" } else { "everybody_else" }).to_string(),
                Some(("group", group)) => self.w.with("group", &[("x", group)]),
                Some((_, those)) => those.to_string(),
                None => who.clone(),
            };
            let piece = |words: &str| match blank {
                Some((name, blank)) => Text::tapped(words, self.blank_tap(name, "person", blank)),
                None => Text::of(words),
            };
            let at = format!("{here}.{who}");
            if self.w.entry("set_whose")[name].is_null() {
                let one = self.set_one(&at, name, value, None);
                return phrase(self.w.s("set_for"), None, &mut |slot| match slot {
                    "what" => Some(one.clone()),
                    "x" => Some(piece(&words)),
                    _ => None,
                });
            }
            let whose = if who == ME { self.w.s("mine/words").to_string() } else { format!("{words}{}", self.w.s("mine/of")) };
            self.set_one(&at, name, value, Some(&piece(&whose)))
        }).collect()
    }

    /// `whose`: it is only for them.
    fn set_one(&self, here: &str, name: &str, value: &Value, whose: Option<&Text>) -> Text {
        let rule = self.w.data.row("settings", name).unwrap_or(&Value::Null);
        let table = if whose.is_some() { "set_whose" } else { "set" };
        let template = self.w.entry(table)[name].clone();
        let text = match value {
            Value::String(text) => text.clone(),
            Value::Array(words) => words.iter().map(in_words).collect::<Vec<_>>().join(","),
            other => in_words(other),
        };
        let clause = |words: &str, tap: Option<&Tap>| phrase(words, tap, &mut |slot| whose.filter(|_| slot == "whose").cloned());
        // A setting whose rule names a table takes a row of it: a light, a material, a style.
        let of = rule["kind"].as_str().unwrap_or("number");
        let kind = self.w.entry("set_kinds")[name].as_str().unwrap_or(match of {
            "yes-no" => "choice",
            of => of,
        });
        let mut tap = Tap::new(here, kind, value.clone());
        if rule["choices"].is_array() || of == "yes-no" {
            let words = if of == "yes-no" { vec![json!(true), json!(false)] } else { choices(rule).into_iter().map(|word| json!(word)).collect() };
            tap = self.choose_from(tap, words, |word| {
                let word = in_words(word);
                template[word.as_str()].as_str().map_or_else(|| plain(&word), |words| clause(words, None).words())
            });
        } else if rule["kind"] == "number" {
            let (least, most) = crate::data::range(rule);
            tap = tap.and("least", json!(least)).and("most", json!(most));
        }
        match &template {
            // A band for each height of a number: the words are the whole clause.
            Value::Array(_) => clause(self.w.band(&format!("{table}/{name}"), value.as_f64().unwrap_or(1.0)), Some(&tap)),
            Value::Object(words) => clause(words.get(&text).and_then(Value::as_str).unwrap_or(&text), Some(&tap)),
            template => {
                let words = match of {
                    "number" | "choice" => plain(&text),
                    "style" => self.quality(of, value),
                    table => self.w.plain_of(&format!("{table}s"), &text),
                };
                let piece = Text::tapped(&words, tap);
                let template = template.as_str().unwrap_or_else(|| self.w.s("set/other"));
                phrase(template, None, &mut |slot| match slot {
                    "x" | "n" => Some(piece.clone()),
                    "setting" => Some(Text::of(&plain(name))),
                    "whose" => whose.cloned(),
                    _ => None,
                })
            }
        }
    }

    fn tell(&self, at: &str, word: &str) -> Text {
        let tap = Tap::new(at, "words", word);
        let known = self.w.own("events", word).filter(|clause| !clause.contains('{'));
        // What only happens inside goes to nobody else, so it isn't told to everybody.
        let inside = self.w.data.row("events", word).is_some_and(|event| event["inside"] == true);
        let (template, x) = match known {
            Some(clause) if inside => ("tell/inside", clause.to_string()),
            Some(clause) => ("tell/event", clause.to_string()),
            None => ("tell/word", self.slots(&plain(word))),
        };
        let piece = Text::tapped(&x, tap);
        phrase(self.w.s(template), None, &mut |slot| (slot == "x").then(|| piece.clone()))
    }

    fn pick(&self, at: &str, step: &Row) -> Text {
        let options = list_at(&format!("{at}.pick"), step.get("pick"));
        let alone = options.len() == 1;
        if options.len() > self.w.entry("pick_says_all").as_u64().unwrap_or(4) as usize {
            return self.many_options(at, step, &options);
        }
        let each: Vec<Text> = options.into_iter().map(|(at, option)| {
            let mut what = self.do_list(&format!("{at}.do"), option.get("do"), Text::default(), Text::default());
            if what.is_empty() {
                what = Text::of(self.w.s("nothing"));
            }
            let Some(facts) = option.get("if").and_then(Value::as_object).filter(|facts| !facts.is_empty()) else { return what };
            let only_if = self.only_if(&at, facts);
            let template = if alone { self.w.s("also") } else { self.w.s("when_if") };
            phrase(&template.replace("{do}", "{what}"), None, &mut |slot| match slot {
                "if" => Some(only_if.clone()),
                "what" => Some(what.clone()),
                _ => None,
            })
        }).collect();
        if alone && step.get("pick").and_then(|pick| pick[0]["if"].as_object()).is_some_and(|facts| !facts.is_empty()) {
            return Text::joined(each, "", "");
        }
        let long = step.get("pick").and_then(Value::as_array).is_some_and(|options| options.iter().any(|option| option["do"].as_array().is_some_and(|steps| steps.len() > 1)));
        let (between, last) = if long { ("or_longer", "or_longer") } else { ("comma", "or_next") };
        let list = Text::joined(each, self.w.s(between), self.w.s(last));
        let head = Tap::new(at, "step", Value::Object(step.clone()));
        let template = self.w.s("one_of");
        let (before, after) = template.split_once("{list}").unwrap_or((template, ""));
        let mut out = Text::default();
        let trimmed = before.trim_end_matches([':', ' ']);
        out.tap(trimmed, head);
        out.plain(&before[trimmed.len()..]);
        out.push(list);
        out.plain(after);
        out
    }

    /// A long list is named, not read out: "one of 17 things, going by the knot count".
    fn many_options(&self, at: &str, step: &Row, options: &[Step]) -> Text {
        let tap = Tap::new(at, "step", Value::Object(step.clone()));
        let n = options.len().to_string();
        let names: Vec<String> = options.iter().filter_map(|(_, option)| option.get("name")?.as_str()).map(|name| self.slots(name)).collect();
        if names.len() == options.len() {
            let list = names.join(self.w.s("comma"));
            return Text::tapped(&self.w.with("one_of_named", &[("n", &n), ("list", &list)]), tap);
        }
        let mut out = Text::tapped(&self.w.with("one_of_many", &[("n", &n)]), tap);
        let fact = |option: &Row| option.get("if")?.as_object()?.keys().next().cloned();
        if let Some(name) = fact(options[0].1).filter(|name| options.iter().all(|(_, option)| fact(option).as_ref() == Some(name))) {
            let boxed = self.row.get("count").is_some_and(|boxes| boxes.get(&name).is_some());
            let called = if boxed { self.w.with("count/box", &[("x", &plain(&name))]) } else { self.name_words(&name) };
            out.plain(&self.w.with("going_by", &[("x", &called)]));
        }
        out
    }

    /// "the amount is $100 or more".
    fn only_if(&self, at: &str, facts: &Row) -> Text {
        let boxes = self.row.get("count").and_then(Value::as_object);
        let each = facts.iter().map(|(name, want)| {
            let form = form_of(want);
            if boxes.is_some_and(|boxes| boxes.contains_key(name)) {
                let called = self.w.with("count/box", &[("x", &plain(name))]);
                let template = self.w.s(&format!("facts/box/{form}")).replace("the {x} count", &called);
                return self.ranged(&template, &format!("{at}.if.{name}"), name, want);
            }
            let rule = &self.w.entry("facts")[name.as_str()];
            // A yes or a no has a whole clause of its own.
            if let Some(words) = want.as_bool().and_then(|yes| rule["if_values"][yes.to_string()].as_str()) {
                let tap = Tap::new(format!("{at}.if.{name}"), "choice", want.clone());
                let said = |yes: &Value| rule["if_values"][yes.to_string()].as_str().unwrap_or_default().to_string();
                return Text::tapped(words, self.choose_from(tap, vec![json!(true), json!(false)], said));
            }
            if let Some(none) = rule["if_none"].as_str().filter(|_| is_none(want)) {
                return Text::tapped(none, self.fact_tap(&format!("{at}.if.{name}"), name, want));
            }
            let own = if form == "is" { &rule["if"] } else { &rule[format!("if_{form}").as_str()] };
            let fallback = || {
                let words = rule["words"].as_str().map_or_else(|| plain(name), str::to_string);
                let other = self.w.s(&format!("facts/other/{}", if form == "is" { "if" } else { form })).replace("{words}", &words);
                if form == "is" { other } else { format!("{words}{} {other}", self.w.s("is_in_range")) }
            };
            let template = own.as_str().map(str::to_string).unwrap_or_else(fallback);
            self.ranged(&template, &format!("{at}.if.{name}"), name, want)
        }).collect();
        Text::joined(each, self.w.s("comma"), self.w.s("and"))
    }
}

/// Which ninth of the place `[across, down]` is in: near enough for a sentence. A tap shows the very spot.
fn region(spot: &Value) -> String {
    let third = |n: usize, low: &'static str, high: &'static str| spot[n].as_f64().and_then(|share| {
        if share < 0.34 { Some(low) } else if share > 0.66 { Some(high) } else { None }
    });
    match (third(1, "top", "bottom"), third(0, "left", "right")) {
        (Some(down), Some(across)) => format!("{down}-{across}"),
        (Some(one), None) | (None, Some(one)) => one.to_string(),
        (None, None) => "middle".to_string(),
    }
}

/// A sound that only goes along with something: no name, no repeat, no place of its own.
fn is_a_sound_beside(step: &Row) -> bool {
    let sound = step.get("play").and_then(Value::as_str).is_some_and(|play| play.starts_with("sound:"));
    sound && ["every", "as", "where", "for"].iter().all(|field| !step.contains_key(*field))
}

pub(super) fn is_drawn(step: &Row) -> bool {
    let play = step.get("play").and_then(Value::as_str);
    step.contains_key("text") || play.is_some_and(|play| !["sound:", "song:", "tap:"].iter().any(|kind| play.starts_with(kind)))
}

fn can_carry_a_sound(step: &Row) -> bool {
    let heard = step.get("play").and_then(Value::as_str).is_some_and(|play| play.starts_with("sound:") || play.starts_with("song:") || play.starts_with("tap:"));
    !step.contains_key("every") && !heard && ["play", "text", "change", "stop"].iter().any(|act| step.contains_key(*act))
}
