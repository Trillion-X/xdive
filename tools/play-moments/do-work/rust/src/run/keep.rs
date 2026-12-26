//! What stays lives through a restart: a garden can grow for a year. What had a length is over by then.

use std::sync::Arc;

use serde_json::{json, Value};

use super::things::New;
use super::{ms, us, About, Again, Stage, Start, What};
use crate::check::{check, Checker};
use crate::data::Row;

impl Stage {
    /// Every moment that wants to be there again after a restart.
    pub fn keep(&self) -> Vec<Value> {
        self.runs.iter().filter(|(_, run)| run.parent.is_none() && !run.test && run.row["how"]["keep"] == true).filter_map(|(id, _)| {
            let mut kept = self.keep_run(*id)?;
            kept["run"] = json!(id);
            // A restart gives nobody more time.
            kept["most_ms"] = json!(self.runs[id].until.map(|until| ms(until.saturating_sub(self.now))));
            Some(kept)
        }).collect()
    }

    fn keep_run(&self, id: u32) -> Option<Value> {
        let run = self.runs.get(&id).filter(|run| run.ending.is_none())?;
        let settings: Vec<Value> = self.settings.iter().filter(|setting| setting.run == id).map(|setting| json!({"name": setting.name, "value": setting.value})).collect();
        let mut things: Vec<Value> = Vec::new();
        let mut groups: Vec<u32> = Vec::new();
        for thing in self.things.values().filter(|thing| thing.run == id && thing.stays && thing.kind != "pick") {
            let spot = self.spot(thing.piece).map(|spot| json!([share(spot.at[0], self.wide), share(spot.at[1], self.tall)]));
            if let Some(at) = groups.iter().position(|group| *group == thing.group) {
                if let (Some(at), Some(spot)) = (things[at]["at"].as_array_mut(), spot) {
                    at.push(spot);
                }
                continue;
            }
            groups.push(thing.group);
            let (kind, what) = thing.plays.split_once(':').unwrap_or((&thing.kind, &thing.words));
            let mut filled = (*thing.filled).clone();
            filled.insert("with".into(), Value::Object((*thing.with).clone()));
            things.push(json!({"kind": kind, "name": what, "thing": thing.name, "step": *thing.step, "filled": filled, "about": keep_about(&thing.about), "at": spot.map(|spot| vec![spot]).unwrap_or_default()}));
        }
        let again: Vec<Value> = self.later.iter().filter_map(|((at, _), what)| match what {
            What::Step { run, step, about, again: Some(again) } if *run == id && again.until.is_none() => {
                Some(json!({"step": **step, "about": keep_about(about), "in": ms(at.saturating_sub(self.now))}))
            }
            _ => None,
        }).collect();
        let inside: Vec<Value> = self.runs.iter().filter(|(_, inner)| inner.parent == Some(id)).filter_map(|(inner, _)| self.keep_run(*inner)).collect();
        let boxes: Row = run.boxes.iter().map(|(name, count)| (name.clone(), count.to_value())).collect();
        if settings.is_empty() && things.is_empty() && again.is_empty() && inside.is_empty() && !run.boxes.values().any(|count| count.keep) {
            return None;
        }
        Some(json!({"row": *run.row, "name": run.name, "event": run.event, "people": run.people, "blanks": run.blanks, "facts": run.facts, "outside": run.outside,
            "boxes": boxes, "settings": settings, "things": things, "again": again, "inside": inside}))
    }

    /// Puts what was kept back on the stage, without its arrival. Gives the number of each run and its row.
    pub fn bring_back(&mut self, kept: &Value) -> Vec<Value> {
        self.coming_back = true;
        self.cause += 1;
        let runs = kept.as_array().into_iter().flatten().filter_map(|one| {
            let run = self.bring_run_back(one, None)?;
            self.give_time(run, one["most_ms"].as_f64());
            Some(json!({"run": run, "row": self.runs[&run].id}))
        }).collect();
        self.coming_back = false;
        self.unsettled = true;
        self.drain();
        self.settle();
        runs
    }

    fn bring_run_back(&mut self, kept: &Value, parent: Option<u32>) -> Option<u32> {
        let checked = check(&self.data, &kept["row"]);
        if !checked.is_whole() || self.runs.len() >= self.most("runs") || parent.is_some_and(|parent| self.runs[&parent].deep >= self.most("nest")) {
            return None;
        }
        let fields = |name: &str| kept[name].as_object().cloned().unwrap_or_default();
        let start = Start {
            event: fields("event"),
            blanks: fields("blanks"),
            facts: fields("facts"),
            boxes: fields("boxes"),
            people: kept["people"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_string).collect(),
            ..Start::default()
        };
        let id = self.enter(checked.row, start, parent.map(|parent| (parent, kept["name"].as_str().unwrap_or_default().to_string())));
        if let Some(run) = self.runs.get_mut(&id) {
            run.outside |= kept["outside"] == true;
        }
        for setting in kept["settings"].as_array().into_iter().flatten() {
            let name = setting["name"].as_str().unwrap_or_default();
            if self.data.row("settings", name).is_some() {
                self.set(id, name, &setting["value"], None);
            }
        }
        for thing in kept["things"].as_array().into_iter().flatten() {
            self.bring_thing_back(id, thing);
        }
        for one in kept["again"].as_array().into_iter().flatten() {
            let (Some(step), about) = (one["step"].as_object(), Arc::new(self.about_back(&one["about"]))) else { continue };
            let Some(every) = step.get("every").and_then(Value::as_f64) else { continue };
            let name = self.filled(id, step, &about).map_or_else(String::new, |step| crate::check::thing_of(&step));
            let again = Again { name, every: us(every).max(1000), until: None };
            self.wait(self.now + us(one["in"].as_f64().unwrap_or(every)), What::Step { run: id, step: Arc::new(step.clone()), about, again: Some(again) });
        }
        for inside in kept["inside"].as_array().into_iter().flatten() {
            self.bring_run_back(inside, Some(id));
        }
        Some(id)
    }

    fn bring_thing_back(&mut self, id: u32, kept: &Value) {
        let mut checker = Checker::new(&self.data);
        checker.boxes = self.runs[&id].boxes.keys().cloned().collect();
        let Some(filled) = checker.step("", &kept["filled"], false).filter(|_| checker.plays()) else { return };
        let words = |name: &str| kept[name].as_str().unwrap_or_default().to_string();
        let at: Vec<[f32; 2]> = kept["at"].as_array().into_iter().flatten().filter_map(|at| Some([at[0].as_f64()? as f32 * self.wide, at[1].as_f64()? as f32 * self.tall])).collect();
        let new = New {
            run: id,
            kind: words("kind"),
            what: words("name"),
            name: words("thing"),
            step: Arc::new(kept["step"].as_object().cloned().unwrap_or_else(|| filled.clone())),
            filled: Arc::new(filled),
            about: Arc::new(self.about_back(&kept["about"])),
            lasts: None,
            due: self.now,
        };
        if matches!(new.kind.as_str(), "sound" | "song") {
            self.sound(&new);
        } else {
            let many = at.len().max(1);
            self.show(&new, many, None, &at);
        }
    }

    fn about_back(&self, kept: &Value) -> About {
        About { facts: kept["facts"].as_object().cloned().unwrap_or_default(), who: kept["who"].as_str().map(str::to_string), cause: self.cause, ..About::default() }
    }
}

fn keep_about(about: &About) -> Value {
    // Numbers of pieces mean nothing tomorrow.
    let facts: Row = about.facts.iter().filter(|(name, _)| !matches!(name.as_str(), "it" | "other")).map(|(name, value)| (name.clone(), value.clone())).collect();
    json!({"facts": facts, "who": about.who})
}

fn share(at: f32, side: f32) -> f64 {
    (f64::from(at / side) * 1e5).round() / 1e5
}
