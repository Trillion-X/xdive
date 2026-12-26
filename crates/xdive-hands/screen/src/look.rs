use crate::rows::Rows;
use cua_driver_core::element_query::{filter_tree, project_elements_for_query, Query};
use image::GenericImage;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};

/// A window by its process and number.
pub(crate) type Window = (i64, u64);

/// How far beside a spot the mouse can be left.
const NEAR: f64 = 8.0;

/// What was in a window at one moment. Always all of it: what a guest wants to see of it changes nothing here.
#[derive(Clone, Debug)]
pub(crate) struct Look {
    pub pid: i64,
    pub window: u64,
    pub app: String,
    pub title: String,
    /// The address of its page where the system tells it, and otherwise its title without what counts in it.
    page: String,
    /// In the order of their numbers, so what holds others comes before them.
    pub things: Vec<Thing>,
    /// The words between them, which are nothing one can press.
    words: Vec<String>,
    /// The app tells what is in it, and not all of that came.
    pub cut: bool,
    /// A password's letters can be read in it right now.
    pub shown: bool,
    /// Where it is on the screen.
    bounds: Option<[f64; 4]>,
    /// Where the app's own menus, notes and dialogs lie over it. What is in them isn't always read.
    over: Vec<[f64; 4]>,
    /// How big the picture with it was. Without one its spots mean nothing.
    pub picture: Option<(u64, u64)>,
}

#[derive(Clone, Debug)]
pub(crate) struct Thing {
    pub token: String,
    pub name: String,
    pub kind: String,
    /// The app's own name for it, where there is one.
    id: String,
    pub index: u64,
    parent: Option<u64>,
    /// Which one it is in there.
    nth: usize,
    /// The web page itself.
    page: bool,
    /// Where it is in the window, and in the picture.
    frame: Option<[f64; 4]>,
    in_picture: Option<[f64; 4]>,
    pub value: Option<String>,
    pub web: bool,
    pub password: bool,
    /// A button, a link or a row in a menu.
    press: bool,
    menu_row: bool,
    /// One can write in it.
    pub field: bool,
}

/// Without the sign that stands for a picture or a part, because browsers name a box with one for each part in it.
fn text(of: &Value) -> String {
    of.as_str().unwrap_or_default().replace('\u{fffc}', "").trim().to_owned()
}

fn holds_spot(frame: Option<[f64; 4]>, [x, y]: [f64; 2]) -> bool {
    frame.is_some_and(|[left, top, w, h]| x >= left && y >= top && x < left + w && y < top + h)
}

/// A title without what counts in it, such as "(3)" or "0:09".
pub(crate) fn steady(title: &str) -> String {
    let letters: String = title.chars().filter(|one| !one.is_numeric()).collect();
    letters.split_whitespace().filter(|word| word.contains(char::is_alphabetic)).collect::<Vec<_>>().join(" ")
}

/// A window's number, which the driver writes as text when it is too big for JavaScript.
pub(crate) fn number(of: &Value) -> Option<u64> {
    of.as_u64().or_else(|| of.as_str()?.parse().ok())
}

impl Look {
    pub fn read(words: &Value, rows: &Rows) -> Option<Self> {
        let list = |name: &str| words[name].as_array().into_iter().flatten();
        let bounds = ["x", "y", "width", "height"].map(|side| words["window_bounds"][side].as_f64());
        let corner = [bounds[0].unwrap_or_default(), bounds[1].unwrap_or_default()];
        let over = |one: &Value| {
            let [x, y, w, h] = ["x", "y", "width", "height"].map(|side| one["bounds"][side].as_f64().unwrap_or_default());
            [x - corner[0], y - corner[1], w, h]
        };
        let mut things: Vec<_> = list("elements").filter_map(|one| Thing::read(one, corner, rows)).collect();
        things.sort_by_key(|thing| thing.index);
        let mut inside = BTreeMap::new();
        for thing in &mut things {
            let nth = inside.entry(thing.parent).or_insert(0);
            (thing.nth, *nth) = (*nth, *nth + 1);
        }
        let title = text(&words["window_title"]);
        let address = list("elements").filter(|one| rows.page(&text(&one["role"]))).find_map(|one| one["url"].as_str());
        let cut = words["truncated"] == true || words.get("web_content_pending").is_some() || !things.is_empty() && (words["elements_complete"] == false || words["degraded"] == true);
        Some(Self {
            pid: words["pid"].as_i64()?,
            window: number(&words["window_id"])?,
            app: text(&words["app_name"]),
            page: address.map_or_else(|| steady(&title), str::to_owned),
            title,
            cut,
            things,
            words: list("observations").map(|one| text(&one["label"])).collect(),
            shown: false,
            over: list("popups").chain(list("dialogs")).map(over).collect(),
            bounds: bounds.iter().all(Option::is_some).then(|| bounds.map(Option::unwrap_or_default)),
            picture: words["screenshot_width"].as_u64().zip(words["screenshot_height"].as_u64()),
        })
    }

    pub fn at(&self) -> Window {
        (self.pid, self.window)
    }

    pub fn by_token(&self, token: &str) -> Option<&Thing> {
        self.things.iter().find(|thing| thing.token == token)
    }

    /// Everything in it could be read. Otherwise a password box can be there unseen.
    pub fn whole(&self) -> bool {
        !self.cut && !self.things.is_empty()
    }

    /// The smallest thing at this spot of the picture. Of two as big as each other, the one inside.
    pub fn under(&self, x: f64, y: f64) -> Option<&Thing> {
        let size = |thing: &&Thing| thing.in_picture.map_or(f64::MAX, |[_, _, w, h]| w * h);
        let here = self.things.iter().filter(|thing| holds_spot(thing.in_picture, [x, y]));
        here.min_by(|a, b| size(a).total_cmp(&size(b)).then(b.index.cmp(&a.index)))
    }

    fn scale(&self) -> f64 {
        self.bounds.zip(self.picture).map_or(1.0, |([_, _, w, _], (wide, _))| w / wide as f64)
    }

    /// Where a press lands in the window: on this spot of the picture, or on the middle of this thing.
    fn lands(&self, spot: Option<[f64; 2]>, thing: Option<&Thing>) -> Option<[f64; 2]> {
        let middle = thing.and_then(|thing| thing.frame).map(|[x, y, w, h]| [x + w / 2.0, y + h / 2.0]);
        spot.map(|spot| spot.map(|side| side * self.scale())).or(middle)
    }

    /// Whether something that lies over the window gets that press. A row of a menu that was read is what it says.
    pub fn is_covered(&self, spot: Option<[f64; 2]>, thing: Option<&Thing>) -> bool {
        self.lies_over(spot, thing) && !thing.is_some_and(|thing| thing.menu_row)
    }

    fn lies_over(&self, spot: Option<[f64; 2]>, thing: Option<&Thing>) -> bool {
        self.lands(spot, thing).is_some_and(|at| self.over.iter().any(|one| holds_spot(Some(*one), at)))
    }

    /// `say` for a press in front, which goes to whatever is on top. Nobody can say here what that is, so everything else
    /// that one can press there is told too.
    pub fn say_pressed(&self, thing: &Thing, spot: Option<[f64; 2]>) -> Value {
        let mut say = self.say(thing);
        let Some(at) = self.lands(spot, Some(thing)).filter(|_| !(thing.menu_row && self.lies_over(spot, Some(thing)))) else { return say };
        let there = |one: &&Thing| one.press && one.index != thing.index && one.name != thing.name && !one.name.is_empty() && holds_spot(one.frame.or(one.in_picture), at);
        let with: Vec<_> = self.things.iter().filter(there).map(|one| &*one.name).filter(|name| !say["in"].as_array().is_some_and(|names| names.contains(&json!(name)))).collect();
        if !with.is_empty() {
            say["with"] = json!(with);
        }
        say
    }

    /// The part of the screen, left, top, right and bottom, with these spots of the picture in it, or this thing, or all of
    /// the window.
    pub fn around(&self, spots: &[[f64; 2]], thing: Option<&Thing>) -> Option<[f64; 4]> {
        let [x, y, w, h] = self.bounds?;
        let scale = self.scale();
        let mut boxes: Vec<_> = spots.iter().map(|[x, y]| [x * scale, y * scale, 0.0, 0.0]).collect();
        if boxes.is_empty() {
            boxes.push(thing.and_then(|thing| thing.frame).unwrap_or([0.0, 0.0, w, h]));
        }
        let side = |of: fn(&[f64; 4]) -> f64, more: fn(f64, f64) -> f64| boxes.iter().map(of).reduce(more).unwrap_or_default();
        Some([x + side(|b| b[0], f64::min) - NEAR, y + side(|b| b[1], f64::min) - NEAR, x + side(|b| b[0] + b[2], f64::max) + NEAR, y + side(|b| b[1] + b[3], f64::max) + NEAR])
    }

    /// Where its password boxes are, each with its window and with where that window is.
    pub fn boxes(&self) -> impl Iterator<Item = (Window, [f64; 4], [f64; 4])> + '_ {
        let frames = self.things.iter().filter(|thing| thing.password).filter_map(|thing| thing.frame);
        frames.map(|frame| (self.at(), self.bounds.unwrap_or_default(), frame))
    }

    /// The part of the screen that a picture of it shows: all of the window, or what the driver makes of these corners when it
    /// zooms in.
    pub fn part(&self, zoom: Option<[f64; 4]>) -> Option<[f64; 4]> {
        let [x, y, w, h] = self.bounds?;
        let Some(corners) = zoom else { return self.bounds };
        let [left, top, right, bottom] = corners.map(|side| side * self.scale());
        let (wide, high) = ((right - left) * 0.2, (bottom - top) * 0.2);
        let (left, top) = ((left - wide).max(0.0), (top - high).max(0.0));
        Some([x + left, y + top, (right + wide).min(w) - left, (bottom + high).min(h) - top])
    }

    pub fn has_password(&self) -> bool {
        self.things.iter().any(|thing| thing.password)
    }

    pub fn passwords(&self) -> BTreeSet<u64> {
        self.things.iter().filter(|thing| thing.password).map(|thing| thing.index).collect()
    }

    fn holds(&self, thing: &Thing) -> Option<&Thing> {
        let parent = thing.parent.filter(|parent| *parent < thing.index)?;
        self.things.binary_search_by_key(&parent, |one| one.index).ok().map(|at| &self.things[at])
    }

    /// For the owner's rules, and for a person to read. A part of a button comes with the names it sits in, up to that button.
    pub fn say(&self, thing: &Thing) -> Value {
        let mut say = json!({"name": thing.name, "kind": thing.kind});
        let (mut at, mut names) = (thing, Vec::new());
        while let Some(holds) = self.holds(at) {
            names.push(&*holds.name);
            if holds.press {
                names.retain(|name| !name.is_empty() && *name != thing.name);
                if !names.is_empty() {
                    say["in"] = json!(names);
                }
                break;
            }
            at = holds;
        }
        say
    }

    /// What it is and everything it sits in, without the window and the page themselves: titles change while one works.
    fn place<'a>(&'a self, thing: &'a Thing) -> Vec<(&'a str, &'a str, &'a str)> {
        let mut place = vec![(&*thing.kind, &*thing.name, &*thing.id)];
        let mut at = thing;
        while let Some(holds) = self.holds(at) {
            if holds.parent.is_some() && !holds.page {
                place.push((&holds.kind, &holds.name, &holds.id));
            }
            at = holds;
        }
        place
    }

    /// The names right before and after it in its row.
    fn beside(&self, thing: &Thing) -> Vec<&str> {
        let mut at = thing;
        while let Some(holds) = self.holds(at) {
            let row: Vec<_> = self.things.iter().filter(|one| one.parent == Some(holds.index)).collect();
            let here = row.iter().position(|one| one.index == at.index).unwrap_or_default();
            let next = [here.checked_sub(1), Some(here + 1)].into_iter().flatten().filter_map(|at| row.get(at));
            let names: Vec<_> = next.map(|one| &*one.name).filter(|name| !name.is_empty() && *name != thing.name).collect();
            if !names.is_empty() {
                return names;
            }
            at = holds;
        }
        Vec::new()
    }

    /// Whether everything here says what it said then. What is written in fields may differ.
    fn reads_like(&self, then: &Look) -> bool {
        let says = |thing: &Thing| (thing.kind.clone(), thing.name.clone(), thing.id.clone(), thing.value.clone().filter(|_| !thing.field));
        self.words == then.words && self.things.iter().map(says).eq(then.things.iter().map(says))
    }

    /// The same thing as `was` in an earlier look, or nothing when that is not sure.
    pub fn same(&self, then: &Look, was: &Thing) -> Option<&Thing> {
        if self.at() != then.at() || was.web && self.page != then.page {
            return None;
        }
        let place = then.place(was);
        let here: Vec<_> = self.things.iter().filter(|thing| self.place(thing) == place).collect();
        let there: Vec<_> = then.things.iter().filter(|thing| then.place(thing) == place).collect();
        // The names next to it that none of those has next to it which looked the same.
        let others: Vec<_> = there.iter().filter(|one| one.index != was.index).flat_map(|one| then.beside(one)).collect();
        let tells: Vec<_> = then.beside(was).into_iter().filter(|name| !others.contains(name)).collect();
        if let ([only], [_]) = (&here[..], &there[..]) {
            // The only "Delete" can be in somebody else's row by now.
            if was.field || tells.is_empty() {
                return Some(only);
            }
        }
        // One that did not move is the same when nothing else changed either, or when it is only a part of the page without a
        // name.
        let still = here.iter().find(|thing| thing.index == was.index && thing.frame == was.frame && was.frame.is_some());
        let plain = !was.press && !was.field && was.name.is_empty();
        if let Some(still) = still.filter(|_| plain || self.reads_like(then)) {
            return Some(still);
        }
        let beside = |one: &Thing| tells.iter().any(|name| self.beside(one).contains(name));
        match here.into_iter().filter(|one| beside(one)).collect::<Vec<_>>()[..] {
            [only] => Some(only),
            _ => None,
        }
    }
}

impl Thing {
    fn read(one: &Value, corner: [f64; 2], rows: &Rows) -> Option<Self> {
        let frame = |of: &str, corner: [f64; 2]| {
            let side = |name: &str| one[of][name].as_f64();
            Some([side("x")? - corner[0], side("y")? - corner[1], side("w")?, side("h")?])
        };
        let (password, kind) = (rows.password(one), text(&one["role"]));
        // The driver calls a field without a name by what is written in it. That is no name, and the owner's own words.
        let name = Some(text(&one["label"])).filter(|name| *name != text(&one["value"])).unwrap_or_default();
        Some(Self {
            token: text(&one["element_token"]),
            name,
            id: text(&one["automation_id"]),
            index: one["element_index"].as_u64()?,
            parent: one["parent_index"].as_u64(),
            nth: 0,
            page: rows.page(&kind),
            frame: frame("frame", corner),
            in_picture: frame("screenshot_frame", [0.0; 2]),
            value: one["value"].as_str().map(str::to_owned),
            web: one["in_web_content"] == true,
            password,
            press: rows.press(&kind),
            menu_row: rows.menu_row(&kind),
            field: rows.field(&kind),
            kind,
        })
    }

    fn size(&self) -> Option<[f64; 2]> {
        self.frame.map(|[_, _, w, h]| [w, h])
    }
}

/// Every password box that was seen, until its window is gone. One whose letters are being shown says that it is an
/// ordinary field. A window can show several pages in turn, such as the tabs of a browser.
#[derive(Default)]
pub(crate) struct Passwords(BTreeMap<Window, Vec<Page>>);

struct Page {
    is: String,
    /// What things on it are called.
    names: BTreeSet<String>,
    boxes: Vec<Field>,
}

#[derive(Clone)]
struct Field {
    name: String,
    /// What it sits in, by names, without what kind of thing it is itself.
    place: Vec<[String; 3]>,
    /// Which one it is in there, and so on outwards.
    nth: Vec<usize>,
    /// Where it is in the window.
    frame: Option<[f64; 4]>,
    /// One can write in it, or it has no letters to read.
    field: bool,
    /// It was there at the last look, next to so many ordinary things that could be taken for it.
    there: bool,
    alike: usize,
    /// One of those can be it, and nobody can say which.
    lost: bool,
}

impl Page {
    /// Whether this look shows the same page. One with another title still is when most of its names are there. With the same
    /// title it is another one only when none of several is.
    fn is(&self, look: &Look, names: &BTreeSet<String>) -> bool {
        let still = self.names.intersection(names).count();
        if self.is == look.page { still > 0 || self.names.len() < 3 || look.cut } else { still * 2 > self.names.len() || names.is_empty() }
    }
}

impl Field {
    fn of(look: &Look, thing: &Thing) -> Self {
        let mut place: Vec<_> = look.place(thing).into_iter().map(|(kind, name, id)| [kind, name, id].map(str::to_owned)).collect();
        place[0][0].clear();
        let nth = std::iter::successors(Some(thing), |one| look.holds(one)).map(|one| one.nth).collect();
        Self { name: thing.name.clone(), place, nth, frame: thing.frame, field: thing.field || thing.password, there: true, alike: 0, lost: false }
    }

    /// First by what it sits in and which one it is there. Then by its name in there, and last by the spot where it is. Its
    /// name alone says nothing: a box without one is called by its letters.
    const WAYS: [fn(&Self, &Self) -> bool; 3] = [
        |a, b| b.field && a.nth == b.nth && a.place == b.place,
        |a, b| !a.name.is_empty() && a.place == b.place,
        |a, b| a.frame.is_some() && a.frame == b.frame,
    ];
}

impl Passwords {
    /// Marks what was a password box before, and everything inside one, because browsers put the letters there.
    pub fn mark(&mut self, look: &mut Look) {
        if !look.has_password() && !self.0.contains_key(&look.at()) {
            return;
        }
        let pages = self.0.entry(look.at()).or_default();
        let web = look.things.iter().any(|thing| thing.web);
        let names: BTreeSet<_> = look.things.iter().filter(|thing| thing.web == web && !thing.page && !thing.password && !thing.name.is_empty()).map(|thing| thing.name.clone()).collect();
        let known = pages.iter().rposition(|page| page.is(look, &names));
        if known.is_none() && !look.has_password() {
            return;
        }
        // The page that was seen last is the last one.
        let mut page = known.map_or_else(|| Page { is: String::new(), names: BTreeSet::new(), boxes: Vec::new() }, |at| pages.remove(at));
        let boxes = &mut page.boxes;
        let all: Vec<_> = look.things.iter().map(|thing| Field::of(look, thing)).collect();
        let (mut met, mut cover) = (vec![false; boxes.len()], BTreeSet::new());
        // Those that are hidden are known for sure, so they are found first.
        for (hidden, way) in [true, false].into_iter().flat_map(|hidden| Field::WAYS.map(|way| (hidden, way))) {
            for (at, one) in boxes.iter_mut().enumerate().filter(|(at, _)| !met[*at]).collect::<Vec<_>>() {
                let is = |(thing, field): &(&Thing, &Field)| thing.password == hidden && !cover.contains(&thing.index) && way(one, field);
                let Some((thing, field)) = look.things.iter().zip(&all).find(is) else { continue };
                if hidden {
                    *one = field.clone();
                }
                (one.frame, one.lost, met[at]) = (field.frame, false, true);
                look.shown |= !hidden;
                cover.insert(thing.index);
            }
        }
        for (thing, field) in look.things.iter().zip(all) {
            if thing.password && cover.insert(thing.index) {
                match boxes.iter().position(|one| one.lost) {
                    Some(at) => (boxes[at], met[at]) = (field, true),
                    None => {
                        boxes.push(field);
                        met.push(true);
                    }
                }
            }
        }
        for (one, met) in boxes.iter_mut().zip(met) {
            let size = one.frame.map(|[_, _, w, h]| [w, h]);
            let alike: Vec<_> = look.things.iter().filter(|thing| !cover.contains(&thing.index) && (thing.field || size.is_some() && thing.size() == size)).map(|thing| thing.index).collect();
            if met {
                (one.there, one.alike) = (true, alike.len());
            } else if one.there {
                // There are more ordinary fields than before, so one of them can be this box, and nobody can say which. Nor can
                // anybody say that it is hidden when not all came.
                let shown = alike.len() > one.alike;
                if shown {
                    cover.extend(alike);
                }
                (one.lost, one.there) = (shown, shown || look.cut);
                look.shown |= one.there;
            }
        }
        if !look.cut || known.is_none() {
            (page.is, page.names) = (look.page.clone(), names);
        }
        pages.push(page);
        for thing in &mut look.things {
            if cover.contains(&thing.index) || thing.parent.is_some_and(|parent| cover.contains(&parent)) {
                cover.insert(thing.index);
                (thing.password, thing.value) = (true, None);
                thing.name.clear();
            }
        }
    }

    /// The windows with one in them, of this app or of all.
    pub fn windows(&self, of: Option<i64>) -> Vec<Window> {
        self.0.keys().copied().filter(|window| of.is_none_or(|pid| window.0 == pid)).collect()
    }

    pub fn forget(&mut self, window: Window) {
        self.0.remove(&window);
    }
}

/// Paints over these places in a picture that shows this part of the screen. A page can show the letters for a moment, between
/// the look before a picture and the one after it.
pub(crate) fn paint_over(picture: Vec<u8>, part: [f64; 4], places: &[[f64; 4]]) -> Option<Vec<u8>> {
    let format = image::guess_format(&picture).ok()?;
    let mut is = image::load_from_memory_with_format(&picture, format).ok()?;
    let (wide, high) = (is.width(), is.height());
    let (across, down) = (f64::from(wide) / part[2], f64::from(high) / part[3]);
    let mut painted = false;
    for [x, y, w, h] in places {
        // A little more, for what is lost in rounding.
        let side = |at: f64, scale: f64, most: u32| (at * scale).clamp(0.0, f64::from(most)) as u32;
        let (left, top) = (side(x - part[0] - 3.0, across, wide), side(y - part[1] - 3.0, down, high));
        let (right, bottom) = (side(x - part[0] + w + 4.0, across, wide), side(y - part[1] + h + 4.0, down, high));
        for (x, y) in (top..bottom).flat_map(|y| (left..right).map(move |x| (x, y))) {
            is.put_pixel(x, y, image::Rgba([0, 0, 0, 255]));
            painted = true;
        }
    }
    if !painted {
        return Some(picture);
    }
    let mut out = std::io::Cursor::new(Vec::new());
    is.write_to(&mut out, format).ok()?;
    Some(out.into_inner())
}

/// Password boxes are blank to guests: not their letters, not how many there are. `known` are the numbers of those that
/// don't say so themselves, and of all that is in one.
pub(crate) fn blank_passwords(words: &mut Value, rows: &Rows, known: &BTreeSet<u64>) {
    let mut blank = Vec::new();
    for list in ["elements", "observations"] {
        for one in words.get_mut(list).and_then(Value::as_array_mut).into_iter().flatten() {
            let is = |number: &str| one[number].as_u64().is_some_and(|index| known.contains(&index));
            if !rows.password(one) && !is("element_index") && !is("parent_index") {
                continue;
            }
            if let Some(one) = one.as_object_mut() {
                blank.extend(one.get("element_index").and_then(Value::as_u64));
                let keep = |name: &str| ["element_index", "element_token", "role", "subrole", "depth", "parent_index", "frame", "screenshot_frame", "automation_id"].contains(&name);
                one.retain(|name, _| keep(name));
                one.insert("password".into(), json!(true));
            }
        }
    }
    if let Some(Value::String(tree)) = words.get_mut("tree_markdown") {
        *tree = blank_rows(tree, &blank);
    }
}

/// How many things a guest gets who asks for no number. The driver's own words say so too.
const PART: usize = 250;

/// What a guest wanted to see of a window: the rows with their words in it, and no more than so many. It comes after the
/// passwords were taken out, so nobody can ask whether one has these letters.
pub(crate) fn part(words: &mut Value, query: Option<&str>, most: Option<usize>) {
    let most = most.unwrap_or(PART);
    let mut tree = words["tree_markdown"].as_str().unwrap_or_default().to_owned();
    if let Some(query) = query {
        tree = filter_tree(&tree, query);
        let query = Query::parse(query);
        let says = |one: &Value| ["role", "label", "value"].iter().any(|name| one[*name].as_str().is_some_and(|text| query.matches(text)));
        words["observations"].as_array_mut().into_iter().for_each(|list| list.retain(says));
    }
    let list = words["elements"].as_array_mut().map(std::mem::take).unwrap_or_default();
    let mut list = project_elements_for_query(list, query, &tree);
    let left = list.len().saturating_sub(most);
    if left > 0 {
        list.sort_by_key(|one| one["element_index"].as_u64());
        // The text ends where the list does.
        let end = tree.lines().position(|line| line.trim_start().starts_with(&format!("- [{}]", list[most]["element_index"]))).unwrap_or_default();
        tree = tree.lines().take(end).flat_map(|line| [line, "\n"]).collect();
        list.truncate(most);
        words["observations"].as_array_mut().into_iter().for_each(|list| list.truncate(most));
        words["left_out"] = json!(format!("{left} more things. Ask with \"query\", or for more with \"max_elements\"."));
    }
    words["returned_element_count"] = json!(list.len());
    (words["tree_markdown"], words["elements"]) = (json!(tree), Value::Array(list));
}

/// Takes the words out of these rows of a tree written as text, and out of the rows under them.
fn blank_rows(tree: &str, blank: &[u64]) -> String {
    let mut under = None;
    let mut out = String::with_capacity(tree.len());
    for line in tree.split_inclusive('\n') {
        let depth = line.len() - line.trim_start().len();
        if under.is_some_and(|under| depth > under) {
            continue;
        }
        under = None;
        let row = line.trim_start().trim_start_matches("- ");
        let index = row.strip_prefix('[').and_then(|row| row.split_once(']')?.0.parse::<u64>().ok());
        if let Some(index) = index.filter(|index| blank.contains(index)) {
            under = Some(depth);
            out.push_str(&format!("{}- [{index}] password box, blank here\n", &line[..depth]));
        } else {
            out.push_str(line);
        }
    }
    out
}

/// The window an ask names by itself.
pub(crate) fn window_of(args: &Map<String, Value>) -> (Option<i64>, Option<u64>) {
    (args.get("pid").and_then(Value::as_i64), args.get("window_id").and_then(number))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn look(title: &str, things: Value) -> Look {
        Look::read(&json!({"snapshot_id": "s1", "pid": 7, "window_id": "9", "app_name": "Shop", "window_title": title, "elements": things}), &Rows::new()).unwrap()
    }

    fn thing(index: u64, name: &str, y: u64) -> Value {
        json!({"element_index": index, "element_token": format!("s1:{index}"), "role": "push button", "label": name, "parent_index": 0,
            "frame": {"x": 0, "y": y, "w": 50, "h": 20}, "screenshot_frame": {"x": 0, "y": y, "w": 50, "h": 20}})
    }

    #[test]
    fn only_what_was_looked_at_is_the_same() {
        let page = json!({"element_index": 0, "role": "frame", "label": "x"});
        let then = look("Shop", json!([page, thing(1, "Cancel", 0), thing(2, "Pay", 30)]));
        let was = then.by_token("s1:1").unwrap();
        // It moved, and the window has another title: still the same one.
        let moved = look("Shop *", json!([page, thing(4, "Pay", 90), thing(5, "Cancel", 60)]));
        assert_eq!(moved.same(&then, was).unwrap().index, 5);
        // Another one is at its place now, and nothing else tells.
        assert!(look("Shop", json!([page, thing(1, "Pay", 0)])).same(&then, was).is_none());
        assert!(look("Shop", json!([page])).same(&then, was).is_none());
    }

    #[test]
    fn of_several_that_look_the_same_the_name_next_to_it_tells() {
        let rows = |names: &[&str]| {
            let mut all = vec![json!({"element_index": 0, "role": "table"})];
            for (at, name) in names.iter().enumerate() {
                let (row, y) = (1 + at as u64 * 3, at as u64 * 30);
                let mut inside = [thing(row + 1, name, y), thing(row + 2, "Delete", y)];
                inside.iter_mut().for_each(|one| one["parent_index"] = json!(row));
                all.push(json!({"element_index": row, "role": "row", "parent_index": 0}));
                all.extend(inside);
            }
            look("Files", json!(all))
        };
        let then = rows(&["Ann", "Bob"]);
        let was = then.by_token("s1:3").unwrap();
        assert_eq!(then.same(&then, was).unwrap().index, 3);
        // A new row on top: Ann's is further down, and at its old place is Zoe's.
        assert_eq!(rows(&["Zoe", "Ann", "Bob"]).same(&then, was).unwrap().index, 6);
        assert!(rows(&["Zoe", "Bob"]).same(&then, was).is_none());
        assert!(rows(&["Ann", "Ann"]).same(&then, was).is_none());
        // Without names nobody can say which one it is, once anything changed.
        let then = rows(&["", ""]);
        let was = then.by_token("s1:3").unwrap();
        assert!(then.same(&then, was).is_some());
        assert!(rows(&["", "", ""]).same(&then, was).is_none());
    }

    #[test]
    fn a_part_of_a_button_says_so() {
        let mut inside = [thing(2, "", 0), thing(3, "later", 0)];
        inside[1]["parent_index"] = json!(2);
        inside[0]["parent_index"] = json!(1);
        inside.iter_mut().for_each(|one| one["role"] = json!("static"));
        let shop = look("Shop", json!([{"element_index": 0, "role": "frame", "label": "Shop"}, thing(1, "Pay later", 0), inside[0], inside[1]]));
        assert_eq!(shop.say(&shop.things[3])["in"], json!(["Pay later"]));
        assert!(shop.say(&shop.things[1]).get("in").is_none());
    }

    #[test]
    fn a_guest_gets_the_part_they_asked_for() {
        let words = || json!({"elements": [thing(1, "Pay", 0), thing(2, "Cancel", 30), thing(3, "Help", 60)], "observations": [{"role": "static", "label": "Total"}],
            "tree_markdown": "- [1] push button \"Pay\"\n- static \"Total\"\n- [2] push button \"Cancel\"\n- [3] push button \"Help\"\n"});
        let names = |words: &Value| words["elements"].as_array().unwrap().iter().map(|one| one["label"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
        let (mut all, mut asked, mut two) = (words(), words(), words());
        part(&mut all, None, None);
        assert_eq!((names(&all).len(), all.get("left_out")), (3, None));
        part(&mut asked, Some("cancel"), None);
        assert_eq!(names(&asked), ["Cancel"]);
        part(&mut two, None, Some(2));
        assert_eq!(names(&two), ["Pay", "Cancel"]);
        assert!(!two["tree_markdown"].as_str().unwrap().contains("Help") && two["left_out"].as_str().unwrap().starts_with('1'), "{two}");
    }

    #[test]
    fn on_a_web_page_another_title_is_another_page() {
        let mut pay = thing(1, "Pay", 0);
        pay["in_web_content"] = json!(true);
        let then = look("Shop A", json!([pay]));
        let was = then.by_token("s1:1").unwrap();
        assert!(look("Shop A", json!([pay])).same(&then, was).is_some());
        assert!(look("Shop B", json!([pay])).same(&then, was).is_none());
    }

    #[test]
    fn what_is_written_in_a_field_is_not_its_name() {
        let field = |text: &str| look("Note", json!([{"element_index": 1, "element_token": "s1:1", "role": "text", "label": text, "value": format!("{text}\n")}]));
        let (then, now) = (field("Dear"), field("Dear Ann"));
        let was = then.by_token("s1:1").unwrap();
        assert_eq!(then.say(was), json!({"name": "", "kind": "text"}));
        assert!(now.same(&then, was).is_some());
    }

    #[test]
    fn a_spot_belongs_to_the_smallest_thing_there() {
        let big = json!({"element_index": 1, "role": "panel", "screenshot_frame": {"x": 0, "y": 0, "w": 400, "h": 400}});
        let seen = look("Shop", json!([big, thing(2, "Pay", 10)]));
        assert_eq!(seen.under(5.0, 15.0).unwrap().name, "Pay");
        assert_eq!(seen.under(5.0, 200.0).unwrap().kind, "panel");
        assert!(seen.under(900.0, 5.0).is_none());
    }

    #[test]
    fn what_lies_over_the_window_gets_the_press() {
        let words = |kind: &str| {
            let mut one = thing(1, "Eye", 40);
            one["role"] = json!(kind);
            json!({"pid": 7, "window_id": 9, "window_bounds": {"x": 100, "y": 0, "width": 400, "height": 300}, "screenshot_width": 200, "screenshot_height": 150, "elements": [one],
                "popups": [{"bounds": {"x": 100, "y": 30, "width": 200, "height": 60}}]})
        };
        let mut seen = Look::read(&words("push button"), &Rows::new()).unwrap();
        assert!(seen.is_covered(Some([20.0, 20.0]), None) && !seen.is_covered(Some([20.0, 60.0]), None));
        seen.things[0].frame = Some([0.0, 40.0, 50.0, 20.0]);
        assert!(seen.is_covered(None, Some(&seen.things[0])));
        // A row of a menu that was read is what it says.
        let menu = Look::read(&words("menu item"), &Rows::new()).unwrap();
        assert!(!menu.is_covered(Some([20.0, 20.0]), Some(&menu.things[0])));
    }

    #[test]
    fn a_password_box_stays_one_while_its_letters_are_shown() {
        let field = |index: u64, name: &str, y: u64, hidden: bool| {
            let mut one = thing(index, name, y);
            (one["role"], one["value"]) = (json!(if hidden { "password text" } else { "entry" }), json!(if hidden { "•••" } else { "hunter2" }));
            one
        };
        let inner = |parent: u64| json!({"element_index": 9, "element_token": "s1:9", "role": "static", "label": "hunter2", "parent_index": parent});
        let mut seen = Passwords::default();
        let mut mark = |things: Value| {
            let mut look = look("Shop", things);
            seen.mark(&mut look);
            (look.shown, look.passwords().into_iter().collect::<Vec<_>>())
        };
        assert_eq!(mark(json!([field(1, "Name", 0, false), field(2, "Password", 30, true)])), (false, vec![2]));
        assert_eq!(mark(json!([field(1, "Name", 0, false), field(2, "Password", 30, false), inner(2)])), (true, vec![2, 9]));
        // It moved, and has another number.
        assert_eq!(mark(json!([field(4, "Name", 50, false), field(5, "Password", 80, false)])), (true, vec![5]));
        // The place alone is enough: a box without a name is called by its letters.
        assert_eq!(mark(json!([field(1, "", 200, false), field(2, "•••", 230, true)])), (false, vec![2]));
        assert_eq!(mark(json!([field(1, "", 200, false), field(2, "hunter2", 230, false)])), (true, vec![2]));
    }

    #[test]
    fn a_password_box_is_known_wherever_its_window_goes_and_until_it_is_gone() {
        let words = |x: u64, title: &str, hidden: bool, cut: bool| {
            let mut one = thing(1, if hidden { "•••" } else { "hunter2" }, 30);
            one["frame"] = json!({"x": x + 5, "y": 30, "w": 50, "h": 20});
            one["role"] = json!(if hidden { "password text" } else { "entry" });
            // A field as big as it is there only while it is hidden, so that guessing by the size finds nothing.
            let mut all = if hidden { vec![one, thing(4, "Name", 200)] } else { vec![one] };
            if cut {
                all.remove(0);
            }
            let words = json!({"pid": 7, "window_id": 9, "window_title": title, "window_bounds": {"x": x, "y": 0, "width": 400, "height": 300}, "elements": all, "truncated": cut});
            Look::read(&words, &Rows::new()).unwrap()
        };
        let mut seen = Passwords::default();
        let mut shown = |mut look: Look| {
            seen.mark(&mut look);
            look.shown
        };
        assert!(!shown(words(0, "Sign in", true, false)));
        assert!(shown(words(300, "Sign in (1)", false, false)));
        assert!(!shown(words(300, "Sign in", true, false)));
        // What wasn't read can't be called hidden.
        assert!(shown(words(300, "Sign in", true, true)));
        assert_eq!((seen.windows(Some(7)), seen.windows(Some(8))), (vec![(7, 9)], vec![]));
        seen.forget((7, 9));
        assert!(seen.windows(None).is_empty());
    }

    /// A page of fields, each with its own name, height and width, and whether it hides its letters.
    fn form(title: &str, fields: &[(&str, u64, u64, bool)], more: &[&str]) -> Look {
        let mut all: Vec<_> = fields.iter().enumerate().map(|(at, (name, y, wide, hidden))| {
            let mut one = thing(1 + at as u64, if name.is_empty() { "hunter2" } else { name }, *y);
            (one["role"], one["value"], one["frame"]["w"]) = (json!(if *hidden { "password text" } else { "entry" }), json!("hunter2"), json!(wide));
            one
        }).collect();
        all.extend(more.iter().enumerate().map(|(at, name)| thing(20 + at as u64, name, 300)));
        look(title, json!(all))
    }

    #[test]
    fn a_password_box_without_a_name_is_known_by_where_it_sits() {
        let mut seen = Passwords::default();
        let mut mark = |mut look: Look| {
            seen.mark(&mut look);
            (look.shown, look.passwords().into_iter().collect::<Vec<_>>())
        };
        let names = ["Eye", "Help", "Sign in"];
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("", 30, 90, true)], &names)), (false, vec![2]));
        // It gets wider and moves in the same moment.
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("", 50, 300, false)], &names)), (true, vec![2]));
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("", 30, 90, true)], &names)), (false, vec![2]));
        // Another field came in before it as well. Nobody can say which one it is, so nobody reads any of them.
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("Town", 30, 80, false), ("", 70, 300, false)], &names)), (true, vec![1, 2, 3]));
        // It is hidden again, and then it is gone.
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("Town", 30, 80, false), ("", 70, 90, true)], &names)), (false, vec![3]));
        assert_eq!(mark(form("Sign in", &[("Name", 0, 90, false), ("Town", 30, 80, false)], &names)), (false, vec![]));
    }

    #[test]
    fn a_password_box_is_painted_over_in_every_picture() {
        let words = json!({"pid": 7, "window_id": 9, "window_title": "Sign in", "window_bounds": {"x": 100, "y": 50, "width": 400, "height": 300}, "screenshot_width": 200,
            "screenshot_height": 150, "elements": [{"element_index": 0, "role": "password text", "frame": {"x": 140, "y": 90, "w": 100, "h": 40}}]});
        let look = Look::read(&words, &Rows::new()).unwrap();
        let places: Vec<_> = look.boxes().map(|(_, at, [x, y, w, h])| [at[0] + x, at[1] + y, w, h]).collect();
        assert_eq!(places, [[140.0, 90.0, 100.0, 40.0]]);
        let zoom = look.part(Some([50.0, 50.0, 100.0, 100.0]));
        assert_eq!((look.part(None), zoom), (Some([100.0, 50.0, 400.0, 300.0]), Some([180.0, 130.0, 140.0, 140.0])));
        for (part, [wide, high], inside, outside) in [
            (look.part(None).unwrap(), [200, 150], [[20, 20], [69, 39]], [[15, 30], [80, 30], [40, 50]]),
            ([0.0, 0.0, 800.0, 600.0], [400, 300], [[70, 45], [119, 64]], [[65, 50], [125, 50], [75, 70]]),
        ] {
            for format in [image::ImageFormat::Png, image::ImageFormat::Jpeg] {
                let red = image::DynamicImage::ImageRgb8(image::RgbImage::from_pixel(wide, high, image::Rgb([255, 0, 0])));
                let mut picture = std::io::Cursor::new(Vec::new());
                red.write_to(&mut picture, format).unwrap();
                let is = image::load_from_memory(&paint_over(picture.into_inner(), part, &places).unwrap()).unwrap().to_rgb8();
                assert!(inside.iter().all(|[x, y]| is.get_pixel(*x, *y)[0] < 60) && outside.iter().all(|[x, y]| is.get_pixel(*x, *y)[0] > 200), "{format:?} {part:?}");
            }
        }
        assert!(paint_over(b"no picture".to_vec(), [0.0, 0.0, 1.0, 1.0], &places).is_none());
    }

    #[test]
    fn a_field_on_the_next_page_is_no_password_box() {
        let mut seen = Passwords::default();
        let mut mark = |mut look: Look| {
            seen.mark(&mut look);
            (look.shown, look.passwords().into_iter().collect::<Vec<_>>())
        };
        let sign_in = |hidden: bool| form("Sign in", &[("Name", 0, 90, false), ("", 30, 90, hidden)], &["Eye", "Help", "Sign in"]);
        assert_eq!(mark(sign_in(true)), (false, vec![2]));
        // The very same place, size and number.
        let next = form("Your account", &[("Street", 0, 90, false), ("", 30, 90, false)], &["Save", "Back"]);
        assert_eq!(mark(next.clone()), (false, vec![]));
        // Also under the old title, when nothing of the old page is there. But a new title alone is no new page.
        assert_eq!(mark(Look { page: "Sign in".into(), ..next }), (false, vec![]));
        assert_eq!(mark(sign_in(false)), (true, vec![2]), "it is there again, and its letters are shown");
        assert_eq!(mark(Look { page: "Welcome".into(), ..sign_in(false) }), (true, vec![2]));
    }

    #[test]
    fn the_only_one_with_that_name_can_be_another_ones_by_now() {
        let row = |name: &str| look("Files", json!([{"element_index": 0, "role": "table"}, thing(1, name, 0), thing(2, "Delete", 0)]));
        let then = row("Ann");
        let was = then.by_token("s1:2").unwrap();
        assert!(row("Ann").same(&then, was).is_some());
        assert!(row("Zoe").same(&then, was).is_none());
    }

    #[test]
    fn a_title_that_counts_is_no_new_page_and_an_address_says_more() {
        let page = |title: &str, address: Option<&str>| {
            let mut pay = thing(1, "Pay", 0);
            pay["in_web_content"] = json!(true);
            // On every page the whole page is called like its title.
            look(title, json!([{"element_index": 0, "role": if address.is_some() { "AXWebArea" } else { "document web" }, "label": title, "url": address}, pay]))
        };
        let same = |a: Look, b: Look| b.same(&a, a.by_token("s1:1").unwrap()).is_some();
        assert!(same(page("Chat (3)", None), page("Chat (4)", None)) && same(page("0:09 left", None), page("0:10 left", None)));
        assert!(same(page("Chat", None), page("(1) Chat", None)) && !same(page("第3章", None), page("第3回", None)));
        assert!(!same(page("Chat", None), page("Shop", None)));
        assert!(same(page("Chat", Some("https://a/1")), page("Ann wrote!", Some("https://a/1"))));
        assert!(!same(page("Order 1", Some("https://a/1")), page("Order 1", Some("https://a/2"))));
    }

    #[test]
    fn everything_one_can_press_at_a_spot_is_told() {
        let mut link = thing(1, "n9", 10);
        link["role"] = json!("link");
        let mut pay = thing(2, "Pay", 0);
        (pay["frame"], pay["screenshot_frame"]) = (json!({"x": 0, "y": 0, "w": 400, "h": 100}), json!({"x": 0, "y": 0, "w": 400, "h": 100}));
        let mut words = thing(3, "Total", 0);
        (words["role"], words["frame"], words["screenshot_frame"]) = (json!("static"), pay["frame"].clone(), pay["frame"].clone());
        let seen = look("Shop", json!([link, pay, words, thing(4, "Help", 200)]));
        let under = seen.under(5.0, 15.0).unwrap();
        assert_eq!((&*under.name, &seen.say_pressed(under, Some([5.0, 15.0]))["with"]), ("n9", &json!(["Pay"])));
        // By its number the driver presses the middle of it.
        assert_eq!(seen.say_pressed(under, None)["with"], json!(["Pay"]));
        assert!(seen.say_pressed(&seen.things[3], None).get("with").is_none());
        assert!(seen.say(under).get("with").is_none(), "without the mouse nothing else gets it");
    }

    #[test]
    fn a_password_box_tells_nothing() {
        let mut words = json!({
            "elements": [{"element_index": 3, "role": "password text", "label": "hunter2", "value": "hunter2", "description": "7 letters"}],
            "tree_markdown": "- [2] entry \"Name\"\n  - [3] password text \"hunter2\" value=\"hunter2\"\n    - label \"hunter2\"\n  - [4] push button \"Go\"\n",
        });
        blank_passwords(&mut words, &Rows::new(), &BTreeSet::new());
        let said = words.to_string();
        assert!(!said.contains("hunter2") && !said.contains("7 letters"), "{said}");
        assert!(said.contains("[4] push button") && said.contains("[2] entry"), "{said}");
        assert_eq!(words["elements"][0]["password"], true);
    }
}
