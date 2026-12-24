//! Random orders of everything. A second, much simpler set of books is kept beside the room, and compared after every step.
mod common;
use common::*;
use proptest::prelude::*;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use xdive_room::{Answers, Keep, May, Message, Outcome, Room, ThingView, Told, Words};

/// The last is not in the room at the start.
const PEOPLE: [&str; 6] = ["host", "p1", "p2", "p3", "p4", "p5"];
const THINGS: [&str; 3] = ["t0", "t1", "t2"];
const ACTIONS: [&str; 2] = ["a0", "a1"];
const FORGET_AFTER: u64 = 6;
const KEPT_PER_THING: usize = 3;
const KEPT_BYTES: usize = 50;
const THINGS_BYTES: usize = 84;
const WATCH_BYTES: usize = 20;

#[derive(Clone, Debug)]
struct Step {
    /// Who does it, on which of their two devices.
    by: usize,
    second_device: bool,
    waits: u64,
    what: What,
}

#[derive(Clone, Debug)]
enum What {
    Invite { who: usize, with: Option<usize>, until: Option<u64> },
    /// Newcomers use an invite, and people the room knows use none, unless they `mix_up` the two.
    Join { mix_up: bool },
    Leave,
    Offer { thing: usize, see: bool, long: usize },
    Say { thing: usize, key: Option<u8>, long: usize },
    Ask { thing: usize, action: usize, no_answer: bool, private: bool },
    Yes { who: usize, thing: usize, action: usize, until: Option<u64> },
    See { who: usize, thing: usize, yes: bool },
    SayInRoom { who: usize, yes: bool },
    YesToOne { number: u64 },
    Withdraw { who: usize, thing: usize, action: usize },
    WithdrawOne { number: u64 },
    /// Answers one of the asks on their own things, or some number, which may be over or never have been.
    Answer { which: u64, known: bool, private: bool, more: bool },
    /// Types into one of the open asks, whoever made it.
    Into { which: u64, elsewhere: bool },
    Watch { things: Vec<bool> },
    RemovePerson { who: usize },
    RemoveThing { thing: usize },
    Tick,
}

fn steps() -> impl Strategy<Value = Vec<Step>> {
    let (who, thing, action) = (0..PEOPLE.len(), 0..THINGS.len(), 0..ACTIONS.len());
    let until = || prop::option::of(1..40u64);
    let key = || prop::option::weighted(0.8, 0..5u8);
    let what = prop_oneof![
        5 => (who.clone(), prop::option::of(who.clone()), until()).prop_map(|(who, with, until)| What::Invite { who, with, until }),
        9 => prop::bool::weighted(0.15).prop_map(|mix_up| What::Join { mix_up }),
        6 => Just(What::Leave),
        4 => (thing.clone(), any::<bool>(), 0..50usize).prop_map(|(thing, see, long)| What::Offer { thing, see, long }),
        6 => (thing.clone(), key(), 0..15usize).prop_map(|(thing, key, long)| What::Say { thing, key, long }),
        8 => (thing.clone(), action.clone(), prop::bool::weighted(0.3), any::<bool>())
            .prop_map(|(thing, action, no_answer, private)| What::Ask { thing, action, no_answer, private }),
        6 => (who.clone(), thing.clone(), action.clone(), until()).prop_map(|(who, thing, action, until)| What::Yes { who, thing, action, until }),
        2 => (who.clone(), thing.clone(), any::<bool>()).prop_map(|(who, thing, yes)| What::See { who, thing, yes }),
        1 => (who.clone(), any::<bool>()).prop_map(|(who, yes)| What::SayInRoom { who, yes }),
        4 => (1..12u64).prop_map(|number| What::YesToOne { number }),
        2 => (who.clone(), thing.clone(), action).prop_map(|(who, thing, action)| What::Withdraw { who, thing, action }),
        1 => (1..12u64).prop_map(|number| What::WithdrawOne { number }),
        10 => (1..12u64, prop::bool::weighted(0.8), prop::bool::weighted(0.2), prop::bool::weighted(0.7))
            .prop_map(|(which, known, private, more)| What::Answer { which, known, private, more }),
        6 => (1..12u64, prop::bool::weighted(0.1)).prop_map(|(which, elsewhere)| What::Into { which, elsewhere }),
        3 => prop::collection::vec(any::<bool>(), THINGS.len()).prop_map(|things| What::Watch { things }),
        1 => who.prop_map(|who| What::RemovePerson { who }),
        1 => thing.prop_map(|thing| What::RemoveThing { thing }),
        1 => Just(What::Tick),
    ];
    // The host does the most, and those who start outside the least.
    let by = prop_oneof![4 => Just(0), 6 => 1..=3usize, 2 => 4..=5usize];
    let step = (by, prop::bool::weighted(0.25), 0..6u64, what)
        .prop_map(|(by, second_device, waits, what)| Step { by, second_device, waits, what });
    prop::collection::vec(step, 1..90)
}

fn device_of(step: &Step) -> String {
    match (step.by, step.second_device) {
        (0, false) => "host-mac".into(),
        (by, second) => format!("{}-{}", PEOPLE[by], u8::from(second)),
    }
}

/// Four guests start inside, three with a thing each, so the steps get somewhere. The first may invite; the third
/// came with the second.
fn start() -> Room {
    let mut room = room_with(None, json!({ "forget_after_ms": FORGET_AFTER, "kept_per_thing": KEPT_PER_THING, "kept_bytes": KEPT_BYTES, "things_bytes": THINGS_BYTES, "watch_bytes": WATCH_BYTES }));
    for i in 1..=4 {
        let device = format!("{}-0", PEOPLE[i]);
        bring_with(&mut room, PEOPLE[i], "draw", (i == 3).then_some("p2"));
        done(room.join(&device, PEOPLE[i], Words::default(), None, 0));
        done(room.leave(PEOPLE[i], 0));
        if i <= THINGS.len() {
            offer(&mut room, &device, THINGS[i - 1], i != 3, true);
        }
    }
    done(op(&mut room, "host-mac", "yes", json!({ "who": "p1", "about": null, "may": { "ask": "invite" }, "until": null }), 0));
    room
}

fn said(thing: usize, key: Option<u8>, long: usize, at: usize) -> Message {
    let body = json!(format!("{at}{}", "x".repeat(long)));
    Message { keep: key.map(|key| Keep::As(key.to_string())), ..message(Some(THINGS[thing]), "s", body) }
}

fn words(at: usize, long: usize) -> String {
    format!("{at}{}", "y".repeat(long))
}

/// Random people hardly ever have something to answer. So a `known` answer is given by somebody who does have a
/// running ask on their things, when there is one. All else about the step stays random.
fn aimed(room: &Room, step: &Step) -> Step {
    let mut step = step.clone();
    if let What::Answer { which, known: true, .. } = &mut step.what {
        let asks_of = |who: &str| room.view(who).map(|view| view.asks).unwrap_or_default();
        let running: Vec<(usize, usize)> = (0..PEOPLE.len())
            .flat_map(|who| asks_of(PEOPLE[who]).into_iter().enumerate().filter(|(_, ask)| ask.running).map(move |(at, _)| (who, at)))
            .collect();
        if let Some((who, at)) = running.get(*which as usize % running.len().max(1)) {
            (step.by, *which) = (*who, *at as u64);
        }
    }
    step
}

/// The ask an `Answer` or `Into` step is about: its thing and its number.
fn chosen(room: &Room, step: &Step) -> (String, u64) {
    let asks_of = |who: &str| room.view(who).map(|view| view.asks).unwrap_or_default();
    let (asks, which, off) = match step.what {
        What::Answer { which, known: true, .. } => (asks_of(PEOPLE[step.by]), which, 0),
        What::Into { which, elsewhere } => (PEOPLE.into_iter().flat_map(asks_of).collect(), which, usize::from(elsewhere)),
        What::Answer { which, .. } => (Vec::new(), which, 0),
        _ => return (String::new(), 0),
    };
    let other = THINGS[which as usize % THINGS.len()];
    match asks.get(which as usize % asks.len().max(1)) {
        Some(ask) if off == 0 => (ask.message.about.clone().unwrap(), ask.number),
        Some(ask) => (other.into(), ask.number),
        None => (other.into(), which),
    }
}

fn take(room: &mut Room, step: &Step, at: usize, now: u64) -> Outcome {
    let device = device_of(step);
    let end = |until: Option<u64>| until.map(|more| now + more);
    let operate = |room: &mut Room, name: &str, body: Value| op(room, &device, name, body, now);
    let see = |who: usize, thing: usize| json!({ "who": PEOPLE[who], "about": THINGS[thing], "may": "see" });
    let decide = |room: &mut Room, yes: bool, mut body: Value| {
        if yes {
            body["until"] = Value::Null;
        }
        operate(room, if yes { "yes" } else { "withdraw" }, body)
    };
    match &step.what {
        What::Invite { who, with, until } => {
            let with = with.map(|with| PEOPLE[with]);
            let room_rights = if step.by == 0 { vec!["offer"] } else { vec![] };
            operate(room, "invite", json!({ "id": format!("i{at}"), "who": PEOPLE[*who], "with": with, "see": true, "say": true, "room": room_rights, "until": end(*until) }))
        }
        What::Join { mix_up } => {
            let who = PEOPLE[step.by];
            let known = room.view(who).is_some();
            let invites = room.view("host").unwrap().invites;
            let theirs = invites.into_iter().rfind(|invite| invite.who.as_deref() == Some(who)).map_or("none".into(), |invite| invite.id);
            room.join(&device, who, json!(at).into(), (known == *mix_up).then_some(theirs.as_str()), now)
        }
        What::Leave => room.leave(&device, now),
        What::Offer { thing, see, long } => operate(room, "offer", json!({ "id": THINGS[*thing], "words": words(at, *long), "open": { "see": see, "say": true } })),
        What::Say { thing, key, long } => room.hear(&device, said(*thing, *key, *long, at), now),
        What::Ask { thing, action, no_answer, private } => {
            room.hear(&device, Message { no_answer: *no_answer, private: *private, ..ask(Some(THINGS[*thing]), ACTIONS[*action], json!(at)) }, now)
        }
        What::Yes { who, thing, action, until } => yes(room, &device, PEOPLE[*who], THINGS[*thing], ACTIONS[*action], end(*until), now),
        What::See { who, thing, yes } => decide(room, *yes, see(*who, *thing)),
        What::SayInRoom { who, yes } => decide(room, *yes, json!({ "who": PEOPLE[*who], "about": null, "may": "say" })),
        What::YesToOne { number } => operate(room, "yes", json!({ "ask": number })),
        What::Withdraw { who, thing, action } => {
            operate(room, "withdraw", json!({ "who": PEOPLE[*who], "about": THINGS[*thing], "may": { "ask": ACTIONS[*action] } }))
        }
        What::WithdrawOne { number } => operate(room, "withdraw", json!({ "ask": number })),
        What::Answer { private, more, .. } => {
            let (thing, number) = chosen(room, step);
            room.hear(&device, Message { private: *private, more: *more, ..answer(&thing, number, json!(at)) }, now)
        }
        What::Into { .. } => {
            let (thing, number) = chosen(room, step);
            room.hear(&device, Message { into: Some(number), ..ask(Some(&thing), "keys", json!(at)) }, now)
        }
        What::Watch { things } => {
            let chosen = THINGS.iter().zip(things).filter(|(_, yes)| **yes).map(|(thing, _)| (thing.to_string(), Value::Null));
            operate(room, "watch", Value::Object(chosen.collect()))
        }
        What::RemovePerson { who } => operate(room, "remove", json!({ "who": PEOPLE[*who] })),
        What::RemoveThing { thing } => operate(room, "remove", json!({ "thing": THINGS[*thing] })),
        What::Tick => room.tick(now),
    }
}

struct Owned {
    owner: String,
    device: String,
    open: bool,
    size: usize,
    yes: BTreeMap<(String, String), Option<u64>>,
    see: BTreeMap<String, bool>,
}

#[derive(Default)]
struct Known {
    with: Option<String>,
    left: Option<u64>,
    muted: bool,
    /// Kept by them, oldest first: the thing, the key and the message.
    kept: Vec<(String, String, Message)>,
}

struct Invited {
    who: String,
    by: String,
    with: Option<String>,
    until: Option<u64>,
}

/// The second set of books: written from what was done, never from what the room says it allows.
struct Books {
    things: BTreeMap<String, Owned>,
    devices: BTreeMap<String, String>,
    known: BTreeMap<String, Known>,
    invites: Vec<Invited>,
    removed: BTreeSet<String>,
    /// What the owner was shown for each waiting ask.
    shown: BTreeMap<u64, (String, Message)>,
    /// The asks whose answers only the asker may have.
    private: BTreeSet<u64>,
    /// What runs now: who asked, on which thing, which action.
    running: BTreeMap<u64, (String, String, String)>,
    /// What each device chose to watch.
    watching: BTreeMap<String, BTreeSet<String>>,
    /// What each device believes, from what it was told alone.
    has: BTreeMap<String, BTreeMap<String, ThingView>>,
    told_watched: BTreeMap<String, BTreeMap<String, BTreeSet<String>>>,
}

impl Books {
    /// What ends because its time is over, whatever the step does.
    fn time(&mut self, now: u64) {
        self.invites.retain(|invite| invite.until.is_none_or(|end| now < end));
        for (id, thing) in &mut self.things {
            thing.yes.retain(|(who, action), until| {
                let lasts = until.is_none_or(|end| now < end);
                if !lasts {
                    self.running.retain(|_, run| *run != (who.clone(), id.clone(), action.clone()));
                }
                lasts
            });
        }
    }

    /// Whether an answer or something typed must be taken: exactly when that ask is running and it is theirs.
    fn must_take(&self, step: &Step, thing: &str, number: u64) -> bool {
        let Some((asker, on, _)) = self.running.get(&number) else { return false };
        let (who, owned) = (PEOPLE[step.by], &self.things[on]);
        let inside = self.devices.contains_key(&device_of(step));
        let theirs = match step.what {
            What::Into { .. } => who == asker && self.devices.get(&owned.device) == Some(&owned.owner),
            _ => who == owned.owner,
        };
        inside && theirs && on == thing
    }

    fn write(&mut self, step: &Step, at: usize, (_, number): &(String, u64), now: u64) {
        let (by, device) = (PEOPLE[step.by].to_string(), device_of(step));
        match &step.what {
            What::Invite { who, with, until } => {
                let who = PEOPLE[*who].to_string();
                assert!(by == "host" || with.map(|with| PEOPLE[with]) == Some(by.as_str()), "a guest's guest comes with them");
                self.invites.retain(|invite| invite.who != who || invite.by == by);
                self.invites.push(Invited { who, by, with: with.map(|with| PEOPLE[with].into()), until: until.map(|more| now + more) });
            }
            What::Join { .. } => {
                if !self.known.contains_key(&by) {
                    let invite = self.invites.iter().any(|invite| invite.who == by);
                    assert!(invite, "a newcomer without an invite");
                }
                self.known.entry(by.clone()).or_default().left = None;
                self.devices.insert(device, by);
                self.forget(now);
            }
            What::Leave => {
                self.watching.remove(&device);
                self.has.remove(&device);
                self.told_watched.remove(&device);
                if let Some(who) = self.devices.remove(&device).filter(|who| !self.is_here(who)) {
                    self.running.retain(|_, (asker, ..)| *asker != who);
                    self.known.get_mut(&who).unwrap().left = Some(now);
                }
            }
            What::Offer { thing, see, long } => {
                let old = self.things.remove(THINGS[*thing]);
                if old.as_ref().is_some_and(|old| old.device != device) {
                    self.running.retain(|_, (_, on, _)| on != THINGS[*thing]);
                }
                let (yes, seen) = old.map(|old| (old.yes, old.see)).unwrap_or_default();
                self.things.insert(THINGS[*thing].into(), Owned { owner: by, device, open: *see, size: thing_size(at, *long), yes, see: seen });
            }
            What::Say { thing, key: Some(key), long } => {
                let (thing, key) = (THINGS[*thing].to_string(), key.to_string());
                let message = said(THINGS.iter().position(|id| *id == thing).unwrap(), key.parse().ok(), *long, at);
                let kept = &mut self.known.get_mut(&by).unwrap().kept;
                kept.retain(|(on, old, _)| *on != thing || *old != key);
                kept.push((thing.clone(), key, message.clone()));
                if kept.iter().filter(|(on, ..)| *on == thing).count() > KEPT_PER_THING {
                    kept.remove(kept.iter().position(|(on, ..)| *on == thing).unwrap());
                }
                let size = |(_, key, message): &(String, String, Message)| {
                    message.id.len() + message.name.len() + message.about.as_ref().unwrap().len() + key.len() + message.body.text().len()
                };
                while kept.iter().map(size).sum::<usize>() > KEPT_BYTES {
                    kept.remove(0);
                }
                // The sender knows what it said itself.
                if let Some(thing) = self.has.get_mut(&device).and_then(|has| has.get_mut(&thing)) {
                    hears(thing, &by, &message);
                }
            }
            What::Yes { who, thing, action, until } => {
                let yes = &mut self.things.get_mut(THINGS[*thing]).unwrap().yes;
                yes.insert((PEOPLE[*who].into(), ACTIONS[*action].into()), until.map(|more| now + more));
            }
            What::Withdraw { who, thing, action } => {
                self.things.get_mut(THINGS[*thing]).unwrap().yes.remove(&(PEOPLE[*who].into(), ACTIONS[*action].into()));
                self.running.retain(|_, run| *run != (PEOPLE[*who].into(), THINGS[*thing].into(), ACTIONS[*action].into()));
            }
            What::See { who, thing, yes } => drop(self.things.get_mut(THINGS[*thing]).unwrap().see.insert(PEOPLE[*who].into(), *yes)),
            What::SayInRoom { who, yes } => self.known.get_mut(PEOPLE[*who]).unwrap().muted = !yes,
            What::Watch { things } => {
                let chosen = self.choose(&by, things);
                self.watching.insert(device, chosen);
            }
            What::WithdrawOne { number } => drop(self.running.remove(number)),
            What::Answer { private, more, .. } => {
                if *private {
                    self.private.insert(*number);
                }
                if !more {
                    self.running.remove(number);
                }
            }
            What::RemoveThing { thing } => self.drop_thing(THINGS[*thing]),
            What::RemovePerson { who } => self.remove(PEOPLE[*who]),
            _ => {}
        }
    }

    fn drop_thing(&mut self, id: &str) {
        self.things.remove(id);
        self.running.retain(|_, (_, on, _)| on != id);
        for known in self.known.values_mut() {
            known.kept.retain(|(on, ..)| on != id);
        }
        for watching in self.watching.values_mut() {
            watching.remove(id);
        }
    }

    fn remove(&mut self, who: &str) {
        let came_with: Vec<String> = self.known.iter().filter(|(_, known)| known.with.as_deref() == Some(who)).map(|(who, _)| who.clone()).collect();
        for guest in came_with {
            self.remove(&guest);
        }
        self.removed.insert(who.into());
        self.known.remove(who);
        self.running.retain(|_, (asker, ..)| asker != who);
        for id in THINGS {
            if self.things.get(id).is_some_and(|thing| thing.owner == who) {
                self.drop_thing(id);
            }
        }
        for thing in self.things.values_mut() {
            thing.yes.retain(|(person, _), _| person != who);
            thing.see.remove(who);
        }
        let devices: Vec<String> = self.devices.iter().filter(|(_, person)| *person == who).map(|(device, _)| device.clone()).collect();
        for device in devices {
            self.devices.remove(&device);
            self.watching.remove(&device);
            self.has.remove(&device);
            self.told_watched.remove(&device);
        }
        self.invites.retain(|invite| invite.who != who && invite.by != who && invite.with.as_deref() != Some(who));
    }

    fn forget(&mut self, now: u64) {
        let depended_on = |who: &str| {
            self.things.values().any(|thing| {
                let given = thing.yes.iter().any(|((person, _), until)| person == who && until.is_none_or(|end| now < end));
                thing.owner == who || given || thing.see.contains_key(who)
            }) || self.known.values().any(|known| known.with.as_deref() == Some(who))
                || self.invites.iter().any(|invite| invite.by == who || invite.with.as_deref() == Some(who))
        };
        let plain = |known: &Known| !known.muted && known.kept.is_empty() && known.left.is_some_and(|left| now - left >= FORGET_AFTER);
        // p1 was given the right to invite, which is more than their invite gave.
        let gone: Vec<String> =
            self.known.iter().filter(|(who, known)| *who != "host" && *who != "p1" && plain(known) && !depended_on(who)).map(|(who, _)| who.clone()).collect();
        for who in gone {
            self.known.remove(&who);
        }
    }

    fn choose(&self, who: &str, things: &[bool]) -> BTreeSet<String> {
        let chosen = THINGS.iter().zip(things).filter(|(thing, yes)| **yes && self.may_see(who, thing));
        chosen.map(|(thing, _)| thing.to_string()).collect()
    }

    /// Whether this step would take its person over what their things or their watching may take together.
    fn too_much(&self, step: &Step, at: usize, now: u64) -> bool {
        let (who, device) = (PEOPLE[step.by], device_of(step));
        // The names of a person and an action, for every yes that still counts.
        let yeses = |owned: &Owned| {
            owned.yes.iter().filter(|(_, until)| until.is_none_or(|end| now < end)).map(|((who, action), _)| who.len() + action.len()).sum::<usize>()
        };
        let theirs = || self.things.iter().filter(|(_, owned)| owned.owner == who);
        let all: usize = theirs().map(|(_, owned)| owned.size + yeses(owned)).sum();
        match &step.what {
            What::Offer { thing, long, .. } => {
                let old: usize = theirs().filter(|(id, _)| *id == THINGS[*thing]).map(|(_, owned)| owned.size).sum();
                all - old + thing_size(at, *long) > THINGS_BYTES
            }
            What::Yes { who, thing, action, .. } => {
                let yes = (PEOPLE[*who].to_string(), ACTIONS[*action].to_string());
                let has = self.things.get(THINGS[*thing]).and_then(|owned| owned.yes.get(&yes)).is_some_and(|until| until.is_none_or(|end| now < end));
                !has && all + yes.0.len() + yes.1.len() > THINGS_BYTES
            }
            What::Watch { things } => {
                let others = self.watching.iter().filter(|(other, _)| **other != device && self.devices[*other] == who);
                // Each is a two-letter id and `null`.
                (others.map(|(_, chosen)| chosen.len()).sum::<usize>() + self.choose(who, things).len()) * 6 > WATCH_BYTES
            }
            _ => false,
        }
    }

    fn is_here(&self, who: &str) -> bool {
        self.devices.values().any(|person| person == who)
    }

    fn may_ask(&self, who: &str, thing: &str, action: &str, now: u64) -> bool {
        self.known.contains_key(who)
            && self.things.get(thing).is_some_and(|owned| {
                owned.owner == who || owned.yes.get(&(who.into(), action.into())).is_some_and(|until| until.is_none_or(|end| now < end))
            })
    }

    fn may_see(&self, who: &str, thing: &str) -> bool {
        self.known.contains_key(who)
            && self.things.get(thing).is_some_and(|owned| owned.owner == who || *owned.see.get(who).unwrap_or(&owned.open))
    }

    /// A device takes in what it was told, as an app would.
    fn listen(&mut self, device: &str, what: &Told) {
        let has = self.has.entry(device.into()).or_default();
        match what {
            Told::View(view) => *has = view.things.iter().map(|thing| (thing.id.clone(), thing.clone())).collect(),
            Told::Thing(thing) => {
                let old = has.remove(&thing.id);
                assert!(thing.said.is_some() != old.is_some(), "kept things are sent once: to whoever does not have them");
                let said = thing.said.clone().or_else(|| old.unwrap().said);
                has.insert(thing.id.clone(), ThingView { said, ..thing.clone() });
            }
            Told::Gone { thing } => {
                has.remove(thing);
                self.told_watched.entry(device.into()).or_default().remove(thing);
            }
            Told::Said(said) => {
                if let Some(thing) = has.get_mut(said.message.about.as_deref().unwrap()) {
                    hears(thing, &said.from, &said.message);
                }
            }
            Told::Removed { who } => {
                for thing in has.values_mut() {
                    thing.said.as_mut().unwrap().retain(|said| said.from != *who);
                }
            }
            Told::Watched { thing, by } => {
                self.told_watched.entry(device.into()).or_default().insert(thing.clone(), by.keys().cloned().collect());
            }
            _ => {}
        }
    }

    /// `before`: the devices inside when the step began. News of a time that ran out still goes to them.
    fn check(&mut self, room: &Room, step: &Step, out: &Outcome, before: &BTreeSet<String>, now: u64) {
        for tell in &out.tell {
            for device in tell.to.iter().filter(|device| self.devices.contains_key(*device)).cloned().collect::<Vec<_>>() {
                self.listen(&device, &tell.what);
            }
            match &tell.what {
                Told::Do { number, from, message } => {
                    let thing = message.about.as_deref().unwrap();
                    let owned = &self.things[thing];
                    assert_eq!(tell.to, std::slice::from_ref(&owned.device), "only the device it is on");
                    assert!(self.is_here(from), "the asker is here");
                    let one_yes = matches!(step.what, What::YesToOne { number: said } if Some(said) == *number)
                        && owned.owner == PEOPLE[step.by]
                        && self.shown.get(&number.unwrap()) == Some(&(from.clone(), message.clone()));
                    assert!(one_yes || self.may_ask(from, thing, &message.name, now), "done without the owner's yes: {message:?}");
                    if let Some(number) = number {
                        self.running.insert(*number, (from.clone(), thing.into(), message.name.clone()));
                    }
                }
                Told::Into { number, from, message } => {
                    let (asker, thing, _) = &self.running[number];
                    assert!(from == asker && from == PEOPLE[step.by] && message.about.as_ref() == Some(thing));
                    assert_eq!(tell.to, std::slice::from_ref(&self.things[thing].device));
                }
                Told::Said(said) => {
                    for device in &tell.to {
                        assert!(self.may_see(&self.devices[device], said.message.about.as_deref().unwrap()));
                    }
                }
                Told::Asked { number, .. } => {
                    if matches!(step.what, What::Ask { private: true, .. }) {
                        self.private.insert(*number);
                    }
                }
                Told::Answered { asked_by, show, message, .. } => {
                    let Some(Answers::Ask(number)) = message.answers else { panic!("an answer to nothing") };
                    let private = self.private.contains(&number);
                    assert_eq!(message.private, private);
                    assert!(!private || tell.to.iter().all(|device| self.devices[device] == *asked_by), "a private answer reached someone else");
                    for device in &tell.to {
                        let person = &self.devices[device];
                        assert!(person == asked_by || self.may_see(person, show));
                    }
                }
                Told::Wants(asked) => {
                    assert!(tell.to.iter().all(|device| self.devices[device] == self.things[asked.message.about.as_ref().unwrap()].owner));
                    let before = self.shown.insert(asked.number, (asked.from.clone(), asked.message.clone()));
                    assert!(before.is_none(), "a number is never used twice");
                }
                _ => assert!(tell.to.iter().all(|device| self.devices.contains_key(device) || before.contains(device))),
            }
        }
        for who in PEOPLE {
            assert_eq!(room.view(who).is_some(), self.known.contains_key(who), "{who} is known");
            for thing in THINGS {
                assert_eq!(room.may(who, Some(thing), &May::See), self.may_see(who, thing), "{who} sees {thing}");
                for action in ACTIONS {
                    assert_eq!(room.may(who, Some(thing), &may_ask(action)), self.may_ask(who, thing, action, now), "{who} {action} {thing}");
                }
            }
        }
        for person in room.view("host").unwrap().people {
            assert_eq!(person.with, self.known[&person.id].with);
        }
        assert_eq!(room.here(), self.devices.values().map(String::as_str).collect());
        for (id, owned) in &self.things {
            let view = room.view(&owned.owner).unwrap();
            let kept = view.things.iter().find(|thing| thing.id == *id).unwrap().said.clone().unwrap();
            let kept: BTreeSet<String> = kept.iter().map(|said| format!("{} {:?}", said.from, said.message)).collect();
            let expected = self.known.iter().flat_map(|(who, known)| known.kept.iter().map(move |(on, _, message)| (who, on, message)));
            assert_eq!(kept, expected.filter(|(_, on, _)| *on == id).map(|(who, _, message)| format!("{who} {message:?}")).collect());

            if self.devices.get(&owned.device) == Some(&owned.owner) {
                let watchers = self.watching.iter().filter(|(device, chosen)| chosen.contains(id) && self.may_see(&self.devices[*device], id));
                let watchers: BTreeSet<String> = watchers.map(|(device, _)| device.clone()).collect();
                let told = self.told_watched.get(&owned.device).and_then(|told| told.get(id)).cloned().unwrap_or_default();
                assert_eq!(told, watchers, "the device with {id} knows who watches");
            }
        }
        for (device, who) in &self.devices {
            let now = room.view(who).unwrap().things;
            let has = &self.has[device];
            assert_eq!(has.keys().collect::<Vec<_>>(), now.iter().map(|thing| &thing.id).collect::<Vec<_>>(), "what {device} has");
            for thing in now {
                let had = &has[&thing.id];
                assert!(thing.said.as_ref().unwrap().iter().all(|said| had.said.as_ref().unwrap().contains(said)));
                assert_eq!(ThingView { said: None, ..had.clone() }, ThingView { said: None, ..thing }, "what {device} knows about it");
            }
        }
    }
}

fn thing_size(at: usize, long: usize) -> usize {
    2 + json!(words(at, long)).to_string().len() + r#"{"see":true,"say":true}"#.len()
}

fn hears(thing: &mut ThingView, from: &str, message: &Message) {
    if let Some(keep) = &message.keep {
        let said = thing.said.as_mut().unwrap();
        said.retain(|old| old.from != from || old.message.keep.as_ref() != Some(keep));
        said.push(xdive_room::Said { from: from.into(), message: message.clone() });
    }
}

/// The books for `start`, where nobody watches anything yet.
fn first_books(room: &Room) -> Books {
    let owned = |i: usize| Owned { owner: PEOPLE[i + 1].into(), device: format!("{}-0", PEOPLE[i + 1]), open: i != 2, size: 2 + r#"{"gives":"anything"}"#.len() + 23, yes: BTreeMap::new(), see: BTreeMap::new() };
    let mut devices: BTreeMap<String, String> = PEOPLE[1..=4].iter().map(|who| (format!("{who}-0"), who.to_string())).collect();
    devices.insert("host-mac".into(), "host".into());
    let with = |who: &str| (who == "p3").then(|| "p2".to_string());
    let invited = |who: &&str| Invited { who: who.to_string(), by: "host".into(), with: with(who), until: None };
    let mut books = Books {
        things: (0..3).map(|i| (THINGS[i].to_string(), owned(i))).collect(),
        known: PEOPLE[..=4].iter().map(|who| (who.to_string(), Known { with: with(who), ..Known::default() })).collect(),
        invites: PEOPLE[1..=4].iter().map(invited).collect(),
        removed: BTreeSet::new(),
        shown: BTreeMap::new(),
        private: BTreeSet::new(),
        running: BTreeMap::new(),
        watching: BTreeMap::new(),
        has: BTreeMap::new(),
        told_watched: BTreeMap::new(),
        devices: devices.clone(),
    };
    for (device, who) in devices {
        books.listen(&device, &Told::View(room.view(&who).unwrap()));
    }
    books
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 4_000, failure_persistence: None, ..ProptestConfig::default() })]

    #[test]
    fn nothing_reaches_a_thing_without_its_owners_yes(steps in steps()) {
        let (mut room, mut now) = (start(), 0);
        let mut books = first_books(&room);
        for (at, step) in steps.iter().enumerate() {
            let step = &aimed(&room, step);
            now += step.waits;
            let before = books.devices.keys().cloned().collect();
            let who = PEOPLE[step.by];
            let newcomer = !books.known.contains_key(who);
            let removed = books.removed.contains(who);
            books.time(now);
            let too_much = books.too_much(step, at, now);
            let chosen = chosen(&room, step);
            let must_take = books.must_take(step, &chosen.0, chosen.1);
            let out = take(&mut room, step, at, now);
            if matches!(step.what, What::Answer { .. } | What::Into { .. }) {
                prop_assert_eq!(out.refused.is_none(), must_take, "a piece or typing: {:?}", out.refused);
            }
            prop_assert!(!too_much || out.refused.is_some());
            let says_so = out.refused.as_ref().is_some_and(|why| why.contains("The most is"));
            prop_assert!(!says_so || too_much, "refused as too much when it is not");
            if let What::Join { mix_up } = step.what {
                prop_assert!(!mix_up || out.refused.is_some(), "an invite is no proof, and none is no invite");
                prop_assert!(!removed || out.refused.is_some(), "removed is removed");
                prop_assert!(newcomer || mix_up || out.refused.is_none(), "whoever is known comes back");
                if newcomer && out.refused.is_none() {
                    // Which of several invites for one name was used is the test's own choice: ask the room, then hold it to that.
                    let with = room.view(who).unwrap().people.into_iter().find(|person| person.id == who).unwrap().with;
                    prop_assert!(books.invites.iter().any(|invite| invite.who == who && invite.with == with));
                    books.known.insert(who.into(), Known { with, ..Known::default() });
                }
            }
            if out.refused.is_none() {
                books.write(step, at, &chosen, now);
            }
            books.check(&room, step, &out, &before, now);
        }
    }

    #[test]
    fn a_room_saved_and_moved_goes_on_the_same(steps in steps(), at in any::<prop::sample::Index>()) {
        let moves = at.index(steps.len());
        let (mut stays, mut moved, mut now) = (start(), start(), 0);
        for (at, step) in steps.iter().enumerate() {
            let step = &aimed(&stays, step);
            if at == moves {
                moved = restored(&moved);
            }
            now += step.waits;
            prop_assert_eq!(take(&mut stays, step, at, now), take(&mut moved, step, at, now));
            prop_assert_eq!(saved(&stays), saved(&moved));
        }
    }
}

/// The random orders above are only worth something if they get far enough to do things.
#[test]
fn the_random_orders_do_reach_every_outcome() {
    use proptest::{strategy::ValueTree, test_runner::TestRunner};
    let mut runner = TestRunner::deterministic();
    let mut seen: BTreeMap<String, u32> = BTreeMap::new();
    for _ in 0..2_000 {
        let steps = steps().new_tree(&mut runner).unwrap().current();
        let (mut room, mut now) = (start(), 0);
        for (at, step) in steps.iter().enumerate() {
            let step = &aimed(&room, step);
            now += step.waits;
            let known = |room: &Room| PEOPLE.map(|who| room.view(who).is_some());
            let before = known(&room);
            let out = take(&mut room, step, at, now);
            *seen.entry("forgotten".into()).or_default() += u32::from(matches!(step.what, What::Join { .. }) && before.iter().zip(known(&room)).any(|(before, now)| *before && !now));
            *seen.entry("removed together".into()).or_default() += u32::from(out.tell.iter().filter(|tell| matches!(tell.what, Told::Removed { .. })).count() > 1);
            let more = |tell: &&xdive_room::Tell| matches!(&tell.what, Told::Answered { message, .. } if message.more);
            *seen.entry("pieces".into()).or_default() += out.tell.iter().filter(more).count() as u32;
            let late = matches!(step.what, What::Answer { .. }) && out.refused.as_ref().is_some_and(|why| why.contains("been stopped"));
            *seen.entry("late or made up".into()).or_default() += u32::from(late);
            let private = |tell: &&xdive_room::Tell| matches!(&tell.what, Told::Answered { message, .. } if message.private);
            *seen.entry("private answers".into()).or_default() += out.tell.iter().filter(private).count() as u32;
            *seen.entry("too much".into()).or_default() += u32::from(out.refused.is_some_and(|why| why.contains("The most is")));
            for tell in out.tell {
                let what = serde_json::to_value(&tell.what).unwrap();
                let name = what.as_object().map_or("ended".into(), |map| map.keys().next().unwrap().clone());
                *seen.entry(name).or_default() += 1;
            }
        }
    }
    println!("{seen:?}");
    for name in ["do", "wants", "asked", "said", "answered", "stop", "stopped", "watched", "gone", "removed", "thing", "view", "invites", "forgotten", "removed together", "private answers", "too much", "pieces", "late or made up", "into"] {
        assert!(seen.get(name).is_some_and(|times| *times > 20), "{name}: {seen:?}");
    }
}
