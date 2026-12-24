use crate::message::{InviteBody, OfferBody, OneAsk, Open, RemoveBody, StandingYes, Withdrawal};
use crate::{Answers, Asked, Invited, Keep, May, Message, Outcome, Person, Said, Tell, ThingView, Told, View, Words};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// What one person may send. Data, chosen by the caller. There is no limit on people, things or rooms.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Limits {
    pub message_bytes: usize,
    /// At most this many in each `per_ms`, over all of one person's devices. Three budgets, so that a cursor
    /// flooding the room can never use up the right to take something back.
    pub messages: u32,
    pub operations: u32,
    pub take_backs: u32,
    pub per_ms: u64,
    /// Things said and kept per person: how many on one thing, and how many bytes in the whole room.
    /// The oldest goes first.
    pub kept_per_thing: usize,
    pub kept_bytes: usize,
    /// What one person's things may take together, in bytes, with the actions they gave a yes for.
    /// There is no limit on how many things.
    pub things_bytes: usize,
    /// What the open invites one person made may take together, in bytes.
    pub invite_bytes: usize,
    /// What one person's devices may together say about how they watch, in bytes.
    pub watch_bytes: usize,
    /// Asks of one person that wait or run at the same time.
    pub open_asks: usize,
    /// How long someone who left stays known, so they can come back without an invite. Later they are forgotten,
    /// unless something here still depends on them.
    pub forget_after_ms: u64,
}

pub struct Opening {
    pub id: String,
    pub host: String,
    /// When the room ends; none means when someone ends it.
    pub ends: Option<u64>,
    pub limits: Limits,
}

/// One room. Save it with serde and read it back anywhere: later calls give the same results.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Room {
    id: String,
    host: String,
    ends: Option<u64>,
    ended: bool,
    limits: Limits,
    now: u64,
    /// No later than the next moment something runs out.
    wake_at: Option<u64>,
    next_ask: u64,
    next_kept: u64,
    key_round: u64,
    people: BTreeMap<String, Member>,
    /// Never emptied: removal outlives every invite and reconnect.
    removed: BTreeSet<String>,
    devices: BTreeMap<String, Device>,
    invites: BTreeMap<String, Invite>,
    /// The room itself is a place its host owns.
    place: Place,
    things: BTreeMap<String, Thing>,
    asks: BTreeMap<u64, Ask>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Member {
    words: Words,
    came_by: Option<String>,
    with: Option<String>,
    /// What their invite gave them in the room, to tell whether anything was given or taken since.
    start: Rule,
    devices: BTreeSet<String>,
    left: Option<u64>,
    messages: Window,
    operations: Window,
    take_backs: Window,
    /// Everything of theirs that is kept, oldest first, and the thing it is about.
    kept: BTreeMap<u64, Option<String>>,
    kept_bytes: usize,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct Window {
    since: u64,
    count: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Device {
    who: String,
    watching: BTreeMap<String, Words>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Invite {
    by: String,
    start: InviteBody,
}

/// The yeses and the kept words of one thing, or of the room. They go when it goes, so a new thing
/// with an old id starts with none.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct Place {
    rules: BTreeMap<String, Rule>,
    /// Oldest first, and each person's own keys to it.
    said: BTreeMap<u64, Said>,
    keys: BTreeMap<String, BTreeMap<String, u64>>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
struct Rule {
    /// None: nothing was decided for this person, so what the thing is open to applies.
    see: Option<Ruling>,
    say: Option<Ruling>,
    ask: BTreeMap<String, Option<u64>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
enum Ruling {
    No,
    Yes { until: Option<u64> },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Thing {
    owner: String,
    /// Where it runs. Only this device is ever told to do something with it.
    device: String,
    words: Words,
    open: Open,
    place: Place,
    /// Who is here and may see it, and which of their devices watch it.
    shown: BTreeSet<String>,
    watched: BTreeMap<String, Words>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Ask {
    from: String,
    thing: String,
    running: bool,
    message: Message,
}

impl Thing {
    fn size(id: &str, words: &Words, place: Option<&Place>) -> usize {
        let rules = place.into_iter().flat_map(|place| &place.rules);
        let yeses: usize = rules.map(|(who, rule)| rule.ask.keys().map(|name| who.len() + name.len()).sum::<usize>()).sum();
        id.len() + words.text().len() + OPEN_BYTES + yeses
    }
}

/// What a thing is open to, as JSON: `{"see":true,"say":true}`. The same for every thing.
const OPEN_BYTES: usize = 23;

fn watch_size(watching: &BTreeMap<String, Words>) -> usize {
    watching.iter().map(|(id, how)| id.len() + how.text().len()).sum()
}

fn lasts(until: Option<u64>, now: u64) -> bool {
    until.is_none_or(|end| now < end)
}

impl Rule {
    /// Turns what has run out into a no, and says which actions ended.
    fn lapse(&mut self, now: u64) -> (bool, Vec<String>) {
        let mut changed = false;
        for ruling in [&mut self.see, &mut self.say].into_iter().flatten() {
            if matches!(ruling, Ruling::Yes { until } if !lasts(*until, now)) {
                *ruling = Ruling::No;
                changed = true;
            }
        }
        let over: Vec<String> = self.ask.iter().filter(|(_, until)| !lasts(**until, now)).map(|(name, _)| name.clone()).collect();
        self.ask.retain(|_, until| lasts(*until, now));
        (changed || !over.is_empty(), over)
    }

    fn ends(&self) -> impl Iterator<Item = u64> + '_ {
        let rulings = [self.see, self.say].into_iter().flatten().filter_map(|ruling| match ruling {
            Ruling::Yes { until } => until,
            Ruling::No => None,
        });
        rulings.chain(self.ask.values().copied().flatten())
    }
}

impl Member {
    fn new(words: Words, start: Rule) -> Self {
        Self {
            words,
            came_by: None,
            with: None,
            start,
            devices: BTreeSet::new(),
            left: None,
            messages: Window::default(),
            operations: Window::default(),
            take_backs: Window::default(),
            kept: BTreeMap::new(),
            kept_bytes: 0,
        }
    }
}

impl Window {
    fn take(&mut self, now: u64, per_ms: u64, most: u32) -> bool {
        if now - self.since >= per_ms {
            *self = Self { since: now, count: 0 };
        }
        self.count += 1;
        self.count <= most
    }
}

/// What a call changed, so only that is looked at again.
#[derive(Default)]
struct News {
    /// Their own view changed as a whole.
    people: BTreeSet<String>,
    things: BTreeSet<String>,
    /// One person and one thing.
    pairs: BTreeSet<(String, String)>,
    /// Things whose device must hear who watches.
    watched: BTreeSet<String>,
}

fn tell(out: &mut Outcome, to: Vec<String>, what: Told) {
    if !to.is_empty() {
        out.tell.push(Tell { to, what });
    }
}

fn unknown_thing(id: &str) -> String {
    format!("There is nothing here called \"{id}\" that you can use.")
}

/// What the caller may do and ask.
impl Room {
    pub fn open(opening: Opening, now: u64) -> Self {
        let host = Member::new(Words::default(), Rule::default());
        Self {
            people: BTreeMap::from([(opening.host.clone(), host)]),
            id: opening.id,
            host: opening.host,
            ends: opening.ends,
            ended: false,
            limits: opening.limits,
            now,
            wake_at: opening.ends,
            next_ask: 1,
            next_kept: 1,
            key_round: 0,
            removed: BTreeSet::new(),
            devices: BTreeMap::new(),
            invites: BTreeMap::new(),
            place: Place::default(),
            things: BTreeMap::new(),
            asks: BTreeMap::new(),
        }
    }

    /// A device comes in.
    ///
    /// `invite` is for newcomers. None means the caller has proved that this device belongs to `who`, by something
    /// only `who` has, such as a key given to them when they first came in. **An invite is never that proof**: anyone
    /// may hold a link. So the host, and everyone the room already knows, come back with None, also when their invite
    /// has run out or was closed. For an open link the caller gives each newcomer a fresh id.
    pub fn join(&mut self, device: &str, who: &str, words: Words, invite: Option<&str>, now: u64) -> Outcome {
        self.run(now, |room, out, news| {
            if let Some(start) = room.may_enter(device, who, &words, invite)? {
                let yes = |allowed| Some(if allowed { Ruling::Yes { until: None } } else { Ruling::No });
                let ask = start.room.into_iter().map(|name| (name, None)).collect();
                let rule = Rule { see: yes(start.see), say: yes(start.say), ask };
                room.place.rules.insert(who.into(), rule.clone());
                let member = Member { came_by: Some(start.id), with: start.with, ..Member::new(Words::default(), rule) };
                room.people.insert(who.into(), member);
            }
            let member = room.people.get_mut(who).expect("known, or just put there");
            member.words = words;
            member.left = None;
            member.devices.insert(device.into());
            let watching = room.devices.get(device).map(|old| old.watching.clone()).unwrap_or_default();
            room.devices.insert(device.into(), Device { who: who.into(), watching });
            // A device that comes back may have missed who is watching its things.
            let on_it = room.things.iter().filter(|(_, thing)| thing.device == device && thing.owner == who);
            news.watched.extend(on_it.map(|(id, _)| id.clone()));
            news.people.insert(who.into());
            let mut others = room.devices_that_see(None, "");
            others.retain(|other| room.who_is(other) != Some(who));
            tell(out, others, Told::Person(room.person(who)));
            room.forget_the_gone();
            Ok(())
        })
    }

    /// A device is gone. Call it when you give up on a connection, not at the first hiccup:
    /// when someone's last device goes, whatever they asked for is stopped.
    pub fn leave(&mut self, device: &str, now: u64) -> Outcome {
        self.run(now, |room, out, news| {
            let Some(Device { who, watching }) = room.devices.remove(device) else { return Ok(()) };
            for id in watching.into_keys() {
                if room.things.get_mut(&id).is_some_and(|thing| thing.watched.remove(device).is_some()) {
                    news.watched.insert(id);
                }
            }
            let now = room.now;
            let member = room.people.get_mut(&who).expect("a device belongs to a member");
            member.devices.remove(device);
            if member.devices.is_empty() {
                member.left = Some(now);
                for thing in room.things.values_mut() {
                    thing.shown.remove(&who);
                }
                room.stop_all_of(&who, "You left.", out);
            }
            tell(out, room.devices_that_see(None, ""), Told::Person(room.person(&who)));
            Ok(())
        })
    }

    /// A message arrives over the checked connection of `device`. That alone says who it is from.
    ///
    /// An ask about the room itself is one of its own operations: invite, offer, watch, yes, withdraw, remove, end.
    pub fn hear(&mut self, device: &str, message: Message, now: u64) -> Outcome {
        self.run(now, |room, out, news| {
            let who = room.who_is(device).ok_or("This device is not in the room.")?.to_string();
            room.count(&who, &message)?;
            if message.show.is_some() && (!message.ask || message.about.is_none()) {
                return Err("Only an ask about a thing can choose where its answer shows.".into());
            }
            if message.keep.is_some() && message.ask {
                return Err("Only something said can be kept.".into());
            }
            let can_be_private = if message.ask { message.about.is_some() } else { matches!(message.answers, Some(Answers::Ask(_))) };
            if message.private && !can_be_private {
                return Err("Only an ask about a thing, or its answer, can be private.".into());
            }
            if message.private && message.show.is_some() {
                return Err("A private answer shows only to you, so it cannot also show somewhere.".into());
            }
            if message.into.is_some() && (!message.ask || message.about.is_none() || message.private || message.show.is_some()) {
                return Err("Only an ask about a thing can go into one that is running, and where answers go was chosen with the first.".into());
            }
            match (message.ask, message.about.clone()) {
                (true, None) => room.operate(device, &who, &message, out, news),
                (true, Some(thing)) => room.ask(device, &who, thing, message, out),
                (false, _) => room.say(device, &who, message, out),
            }
        })
    }

    /// Lets time pass. Call it at `wake_at`, so what runs out does so on time even when nobody speaks.
    pub fn tick(&mut self, now: u64) -> Outcome {
        self.run(now, |_, _, _| Ok(()))
    }

    pub fn wake_at(&self) -> Option<u64> {
        self.wake_at
    }

    pub fn has_ended(&self) -> bool {
        self.ended
    }

    /// How many times people were removed. A caller holding an older key round still owes the others a new key.
    pub fn key_round(&self) -> u64 {
        self.key_round
    }

    pub fn who_is(&self, device: &str) -> Option<&str> {
        self.devices.get(device).map(|device| device.who.as_str())
    }

    /// Everyone inside now. A person with two devices is counted once.
    pub fn here(&self) -> BTreeSet<&str> {
        self.people.iter().filter(|(_, member)| !member.devices.is_empty()).map(|(who, _)| who.as_str()).collect()
    }

    /// Whether this person may do this now, as of the last call. None is the room itself.
    pub fn may(&self, who: &str, about: Option<&str>, may: &May) -> bool {
        let Some(owner) = self.owner_of(about) else { return false };
        if self.ended || !self.people.contains_key(who) {
            return false;
        }
        if owner == who {
            return true;
        }
        let rule = self.place_of(about).and_then(|place| place.rules.get(who));
        let ruling = match may {
            May::Ask(name) => return rule.and_then(|rule| rule.ask.get(name)).is_some_and(|until| lasts(*until, self.now)),
            May::See => rule.and_then(|rule| rule.see),
            May::Say => rule.and_then(|rule| rule.say),
        };
        match ruling {
            Some(Ruling::Yes { until }) => lasts(until, self.now),
            Some(Ruling::No) => false,
            // Nothing decided for them: what the owner opened to everyone, within what they may do in the room.
            None => about.and_then(|id| self.things.get(id)).is_some_and(|thing| {
                (if *may == May::See { thing.open.see } else { thing.open.say }) && self.may(who, None, may)
            }),
        }
    }

    /// Everything this person may know now.
    pub fn view(&self, who: &str) -> Option<View> {
        self.people.get(who)?;
        let sees = self.may(who, None, &May::See);
        Some(View {
            room: self.id.clone(),
            host: self.host.clone(),
            you: who.into(),
            ends: self.ends,
            may_say: self.may(who, None, &May::Say),
            may_ask: self.place.rules.get(who).map(|rule| rule.ask.clone()).unwrap_or_default(),
            people: self.people.keys().filter(|id| sees || *id == who).map(|id| self.person(id)).collect(),
            things: self.things.keys().filter(|id| self.may(who, Some(id), &May::See)).map(|id| self.thing_for(who, id, true)).collect(),
            said: if sees { self.place.said.values().cloned().collect() } else { Vec::new() },
            asks: self
                .asks
                .iter()
                .filter(|(_, ask)| self.things[&ask.thing].owner == who)
                .map(|(number, ask)| ask.shown(*number))
                .collect(),
            invites: self.invites_of(who),
        })
    }
}

impl Ask {
    fn shown(&self, number: u64) -> Asked {
        Asked { number, from: self.from.clone(), message: self.message.clone(), running: self.running }
    }
}

impl Room {
    /// Every call goes through here: time first, then the change, then the news that follows from it.
    fn run(&mut self, now: u64, change: impl FnOnce(&mut Self, &mut Outcome, &mut News) -> Result<(), String>) -> Outcome {
        let mut out = Outcome::default();
        self.now = self.now.max(now);
        if self.wake_at.is_some_and(|at| self.now >= at) {
            self.lapse(&mut out);
        }
        if self.ended {
            out.refused = Some("This room has ended.".into());
            return out;
        }
        let mut news = News::default();
        match change(self, &mut out, &mut news) {
            Ok(()) => self.settle(news, &mut out),
            Err(why) => out.refused = Some(why),
        }
        out
    }

    /// Ends what has run out, and finds the next moment something will.
    fn lapse(&mut self, out: &mut Outcome) {
        if self.ends.is_some_and(|end| self.now >= end) {
            return self.finish(out);
        }
        let now = self.now;
        let mut news = News::default();
        let mut over = Vec::new();
        self.invites.retain(|_, invite| lasts(invite.start.until, now));
        for (who, rule) in &mut self.place.rules {
            if rule.lapse(now).0 {
                news.people.insert(who.clone());
            }
        }
        for (id, thing) in &mut self.things {
            thing.place.rules.retain(|who, rule| {
                let (lapsed, names) = rule.lapse(now);
                if lapsed {
                    news.pairs.insert((who.clone(), id.clone()));
                }
                over.extend(names.into_iter().map(|name| (id.clone(), who.clone(), name)));
                *rule != Rule::default()
            });
        }
        for (thing, who, name) in over {
            self.stop(&thing, &who, Some(&name), "The time for this ran out.", out);
        }
        self.settle(news, out);

        let rules = self.place.rules.values().chain(self.things.values().flat_map(|thing| thing.place.rules.values()));
        let ends = rules.flat_map(Rule::ends).chain(self.invites.values().filter_map(|invite| invite.start.until)).chain(self.ends);
        self.wake_at = ends.min();
    }

    fn wake_by(&mut self, until: Option<u64>) {
        self.wake_at = self.wake_at.into_iter().chain(until).min();
    }

    /// Tells people what the change means for them. Only what changed is looked at, so one person
    /// coming into a full room does not cost a look at every person and every thing.
    fn settle(&mut self, news: News, out: &mut Outcome) {
        if self.ended {
            return;
        }
        let News { people, things, pairs, mut watched } = news;
        for who in &people {
            if let (true, Some(view)) = (self.is_here(who), self.view(who)) {
                tell(out, self.devices_of(who), Told::View(view));
            }
            for id in self.things.keys().cloned().collect::<Vec<_>>() {
                self.look_again(who, &id, &mut watched);
            }
        }
        let here = self.here().into_iter().filter(|_| !things.is_empty());
        let everyone: Vec<String> = here.map(Into::into).collect();
        let on_things = things.iter().flat_map(|id| everyone.iter().map(move |who| (who, id)));
        let on_pairs = pairs.iter().filter(|(_, id)| !things.contains(id)).map(|(who, id)| (who, id));
        for (who, id) in on_things.chain(on_pairs).filter(|(who, _)| !people.contains(*who)) {
            match self.look_again(who, id, &mut watched) {
                (had, true) => tell(out, self.devices_of(who), Told::Thing(self.thing_for(who, id, !had))),
                (true, false) => tell(out, self.devices_of(who), Told::Gone { thing: id.clone() }),
                (false, false) => {}
            }
        }
        for id in watched {
            if let Some(thing) = self.things.get(&id).filter(|thing| self.is_on(thing)) {
                tell(out, vec![thing.device.clone()], Told::Watched { thing: id, by: thing.watched.clone() });
            }
        }
    }

    /// Whether this person had the thing, and whether they see it now.
    fn look_again(&mut self, who: &str, id: &str, watched: &mut BTreeSet<String>) -> (bool, bool) {
        let sees = self.is_here(who) && self.may(who, Some(id), &May::See);
        let (Some(thing), Some(member)) = (self.things.get_mut(id), self.people.get(who)) else { return (false, false) };
        let had = if sees { !thing.shown.insert(who.into()) } else { thing.shown.remove(who) };
        for device in &member.devices {
            let wants = self.devices[device].watching.get(id).filter(|_| sees);
            if thing.watched.get(device) != wants {
                match wants {
                    Some(how) => drop(thing.watched.insert(device.clone(), how.clone())),
                    None => drop(thing.watched.remove(device)),
                }
                watched.insert(id.into());
            }
        }
        (had, sees)
    }

    /// Forgets people who left long enough ago, when nothing here depends on them: they own nothing, have nothing
    /// kept, were given and refused nothing beyond their invite, and brought nobody who is still known.
    fn forget_the_gone(&mut self) {
        let long_gone = |member: &Member| member.left.is_some_and(|left| self.now - left >= self.limits.forget_after_ms);
        let plain = |who: &str, member: &Member| member.kept.is_empty() && self.place.rules.get(who) == Some(&member.start);
        let mut gone: BTreeSet<String> =
            self.people.iter().filter(|(who, member)| **who != self.host && long_gone(member) && plain(who, member)).map(|(who, _)| who.clone()).collect();
        if gone.is_empty() {
            return;
        }
        for thing in self.things.values() {
            gone.remove(&thing.owner);
            for who in thing.place.rules.keys() {
                gone.remove(who);
            }
        }
        for invite in self.invites.values() {
            gone.remove(&invite.by);
            invite.start.with.as_ref().map(|with| gone.remove(with));
        }
        for member in self.people.values() {
            member.with.as_ref().map(|with| gone.remove(with));
        }
        for who in gone {
            self.people.remove(&who);
            self.place.rules.remove(&who);
        }
    }

    fn finish(&mut self, out: &mut Outcome) {
        tell(out, self.devices.keys().cloned().collect(), Told::Ended);
        out.close = self.devices.keys().cloned().collect();
        self.ended = true;
        self.wake_at = None;
        self.devices.clear();
        self.people.clear();
        self.invites.clear();
        self.things.clear();
        self.asks.clear();
        self.place = Place::default();
    }

    fn may_enter(&self, device: &str, who: &str, words: &Words, invite: Option<&str>) -> Result<Option<InviteBody>, String> {
        if self.removed.contains(who) {
            return Err("You were removed from this room.".into());
        }
        if self.who_is(device).is_some_and(|other| other != who) {
            return Err("This device is already here as someone else.".into());
        }
        if words.text().len() > self.limits.message_bytes {
            return Err("What you say about yourself is too long.".into());
        }
        let known = self.people.contains_key(who);
        let Some(invite) = invite else {
            return if known { Ok(None) } else { Err("You need an invite to come in.".into()) };
        };
        if known {
            return Err(format!("\"{who}\" is already known here. An invite does not prove you are them."));
        }
        let start = &self.invites.get(invite).ok_or("This invite has run out or was closed.")?.start;
        let fits = match &start.who {
            Some(name) => name == who,
            None => !self.is_invited(who),
        };
        fits.then(|| Some(start.clone())).ok_or_else(|| format!("This invite is not for \"{who}\"."))
    }

    fn count(&mut self, who: &str, message: &Message) -> Result<(), String> {
        let (limits, now) = (&self.limits, self.now);
        if message.size() > limits.message_bytes {
            return Err(format!("This message is too big. The most is {} bytes.", limits.message_bytes));
        }
        let member = self.people.get_mut(who).expect("a device belongs to a member");
        let operation = message.ask && message.about.is_none();
        let (window, most) = match message.name.as_str() {
            "withdraw" | "remove" | "end" if operation => (&mut member.take_backs, limits.take_backs),
            _ if operation => (&mut member.operations, limits.operations),
            _ => (&mut member.messages, limits.messages),
        };
        window.take(now, limits.per_ms, most).then_some(()).ok_or_else(|| "Too many messages at once. Wait a moment.".into())
    }

    fn say(&mut self, device: &str, who: &str, message: Message, out: &mut Outcome) -> Result<(), String> {
        if let Some(Answers::Ask(number)) = message.answers {
            return self.answer(device, who, number, message, out);
        }
        let about = message.about.as_deref();
        if !self.may(who, about, &May::Say) {
            return Err(match about {
                Some(id) if !self.may(who, about, &May::See) => unknown_thing(id),
                _ => format!("{} has not let you say anything about this.", self.owner_of(about).unwrap_or_default()),
            });
        }
        let to = self.devices_that_see(about, device);
        self.keep(who, &message);
        tell(out, to, Told::Said(Said { from: who.into(), message }));
        Ok(())
    }

    fn keep(&mut self, who: &str, message: &Message) {
        let Some(keep) = &message.keep else { return };
        let (Keep::As(key) | Keep::Forget(key)) = keep;
        let about = message.about.as_deref();
        let old = self.place_of(about).and_then(|place| place.keys.get(who)?.get(key)).copied();
        if let Some(old) = old {
            self.let_go(who, old);
        }
        if matches!(keep, Keep::Forget(_)) {
            return;
        }
        let at = self.next_kept;
        self.next_kept += 1;
        let place = self.place_mut(about);
        place.said.insert(at, Said { from: who.into(), message: message.clone() });
        let keys = place.keys.entry(who.into()).or_default();
        keys.insert(key.clone(), at);
        let (count, oldest) = (keys.len(), keys.values().copied().min());
        let member = self.people.get_mut(who).expect("they are here");
        member.kept.insert(at, message.about.clone());
        member.kept_bytes += message.size();
        if let Some(oldest) = oldest.filter(|_| count > self.limits.kept_per_thing) {
            self.let_go(who, oldest);
        }
        while self.people[who].kept_bytes > self.limits.kept_bytes {
            let oldest = *self.people[who].kept.keys().next().expect("what is kept has bytes");
            self.let_go(who, oldest);
        }
    }

    /// Stops keeping one thing someone said.
    fn let_go(&mut self, who: &str, at: u64) {
        let Some(member) = self.people.get_mut(who) else { return };
        let Some(about) = member.kept.remove(&at) else { return };
        let place = self.place_mut(about.as_deref());
        let said = place.said.remove(&at).expect("the member's list and the place's list agree");
        if let (Some(keys), Some(Keep::As(key))) = (place.keys.get_mut(who), &said.message.keep) {
            keys.remove(key);
            if keys.is_empty() {
                place.keys.remove(who);
            }
        }
        self.people.get_mut(who).expect("just seen").kept_bytes -= said.message.size();
    }

    fn answer(&mut self, device: &str, who: &str, number: u64, mut message: Message, out: &mut Outcome) -> Result<(), String> {
        let ask = self.asks.get(&number).filter(|ask| ask.running && self.things[&ask.thing].owner == who);
        let ask = ask.ok_or("There is no running ask with this number for you to answer. It may have ended or been stopped.")?;
        if message.about.as_ref() != Some(&ask.thing) || message.keep.is_some() {
            return Err("An answer is about the thing that was asked, and is not kept.".into());
        }
        message.private |= ask.message.private;
        let ask = if message.more {
            // Once one piece was private, so is every later one.
            let ask = self.asks.get_mut(&number).expect("just found");
            ask.message.private = message.private;
            ask.clone()
        } else {
            self.asks.remove(&number).expect("just found")
        };
        let mut to: BTreeSet<String> = self.devices_of(&ask.from).into_iter().collect();
        let show = ask.message.show.unwrap_or_else(|| ask.thing.clone());
        // Checked again now: the asker may have lost the right to put something there since they asked.
        if !message.private && (show == ask.thing || self.may(&ask.from, Some(&show), &May::Say)) {
            to.extend(self.devices_that_see(Some(&show), device));
        }
        to.remove(device);
        tell(out, to.into_iter().collect(), Told::Answered { from: who.into(), asked_by: ask.from, show, message });
        Ok(())
    }

    fn ask(&mut self, device: &str, who: &str, id: String, message: Message, out: &mut Outcome) -> Result<(), String> {
        if let Some(number) = message.into {
            return self.ask_into(who, &id, number, message, out);
        }
        let about = Some(id.as_str());
        let allowed = self.may(who, about, &May::Ask(message.name.clone()));
        if !allowed && !self.may(who, about, &May::See) {
            return Err(unknown_thing(&id));
        }
        let thing = &self.things[&id];
        if !self.is_on(thing) {
            return Err(format!("{}'s device with this on it is not here now.", thing.owner));
        }
        if let Some(show) = message.show.as_deref().filter(|show| *show != id) {
            if !self.may(who, Some(show), &May::Say) {
                return Err("You may not put an answer there.".into());
            }
        }
        if message.no_answer {
            if !allowed {
                return Err(format!("You need {}'s yes to \"{}\".", thing.owner, message.name));
            }
            tell(out, vec![thing.device.clone()], Told::Do { number: None, from: who.into(), message });
            return Ok(());
        }
        if self.asks.values().filter(|ask| ask.from == who).count() >= self.limits.open_asks {
            return Err("Too many of your asks are still open.".into());
        }
        let number = self.next_ask;
        self.next_ask += 1;
        let ask = Ask { from: who.into(), thing: id, running: false, message };
        if allowed {
            self.asks.insert(number, ask);
            self.start(number, out);
        } else {
            tell(out, vec![device.into()], Told::Asked { id: ask.message.id.clone(), number, running: false });
            tell(out, self.devices_of(&self.things[&ask.thing].owner), Told::Wants(ask.shown(number)));
            self.asks.insert(number, ask);
        }
        Ok(())
    }

    /// Whoever made an ask may add to it while it runs: the yes for it covers what is typed into it.
    /// Everyone else hears the same as for a number that never was.
    fn ask_into(&self, who: &str, id: &str, number: u64, message: Message, out: &mut Outcome) -> Result<(), String> {
        let fits = |ask: &&Ask| ask.running && ask.from == who && ask.thing == id;
        self.asks.get(&number).filter(fits).ok_or("There is no running ask of yours with this number on this thing.")?;
        let thing = &self.things[id];
        if !self.is_on(thing) {
            return Err(format!("{}'s device with this on it is not here now.", thing.owner));
        }
        tell(out, vec![thing.device.clone()], Told::Into { number, from: who.into(), message });
        Ok(())
    }

    fn start(&mut self, number: u64, out: &mut Outcome) {
        let ask = self.asks.get_mut(&number).expect("the caller found it");
        ask.running = true;
        let (from, message) = (ask.from.clone(), ask.message.clone());
        let device = self.things[&ask.thing].device.clone();
        tell(out, self.devices_of(&from), Told::Asked { id: message.id.clone(), number, running: true });
        tell(out, vec![device], Told::Do { number: Some(number), from, message });
    }

    /// Ends someone's asks on a thing, held or running: one action, or all. The owner is told even when no ask
    /// is listed, because one that expects no answer, such as holding a button down, may still be going on.
    fn stop(&mut self, thing: &str, who: &str, name: Option<&str>, why: &str, out: &mut Outcome) {
        let fits = |ask: &Ask| ask.thing == thing && ask.from == who && name.is_none_or(|name| ask.message.name == name);
        let numbers: Vec<u64> = self.asks.iter().filter(|(_, ask)| fits(ask)).map(|(number, _)| *number).collect();
        for number in numbers {
            self.drop_ask(number, why, out);
        }
        let stop = Told::Stop { thing: thing.into(), who: who.into(), name: name.map(Into::into), number: None };
        tell(out, self.devices_of(&self.things[thing].owner), stop);
    }

    fn drop_ask(&mut self, number: u64, why: &str, out: &mut Outcome) {
        if let Some(ask) = self.asks.remove(&number) {
            tell(out, self.devices_of(&ask.from), Told::Stopped { id: ask.message.id, number, why: why.into() });
        }
    }

    fn stop_all_of(&mut self, who: &str, why: &str, out: &mut Outcome) {
        let asked: BTreeSet<&String> = self.asks.values().filter(|ask| ask.from == who).map(|ask| &ask.thing).collect();
        let has_yes = |thing: &Thing| thing.place.rules.get(who).is_some_and(|rule| !rule.ask.is_empty());
        let things: Vec<String> =
            self.things.iter().filter(|(id, thing)| asked.contains(id) || has_yes(thing)).map(|(id, _)| id.clone()).collect();
        for thing in things {
            self.stop(&thing, who, None, why, out);
        }
    }

    /// The room's own operations: the only names it knows, and the only bodies it opens.
    fn operate(&mut self, device: &str, who: &str, message: &Message, out: &mut Outcome, news: &mut News) -> Result<(), String> {
        let (name, body) = (message.name.as_str(), &message.body);
        match name {
            "invite" => {
                self.invite(who, body.open(name)?)?;
                self.tell_invites(who, out);
            }
            "offer" => self.offer(device, who, body.open(name)?, out, news)?,
            "watch" => {
                let mut watching: BTreeMap<String, Words> = body.open(name)?;
                watching.retain(|id, _| self.may(who, Some(id), &May::See));
                let others = self.people[who].devices.iter().filter(|other| *other != device);
                let total = watch_size(&watching) + others.map(|other| watch_size(&self.devices[other].watching)).sum::<usize>();
                if total > self.limits.watch_bytes {
                    return Err(format!("Your devices say too much about what they watch: {total} bytes. The most is {}.", self.limits.watch_bytes));
                }
                let mut ids: BTreeSet<String> = watching.keys().cloned().collect();
                let old = std::mem::replace(&mut self.devices.get_mut(device).expect("they are here").watching, watching);
                ids.extend(old.into_keys());
                for id in ids {
                    self.look_again(who, &id, &mut news.watched);
                }
            }
            "yes" => match body.open::<OneAsk>(name) {
                Ok(one) => self.yes_to_one(who, one.ask, out)?,
                Err(_) => self.yes(who, body.open(name)?, out, news)?,
            },
            "withdraw" => match body.open::<OneAsk>(name) {
                Ok(one) => self.withdraw_one(who, one.ask, out)?,
                Err(_) => self.withdraw(who, body.open(name)?, out, news)?,
            },
            "remove" => match body.open(name)? {
                RemoveBody::Who(id) => self.remove_person(who, &id, out, news)?,
                RemoveBody::Thing(id) => {
                    let owner = self.owner_of(Some(&id)).ok_or_else(|| unknown_thing(&id))?;
                    if owner != who {
                        self.needs(who, name)?;
                    }
                    self.remove_thing(&id, out);
                }
                RemoveBody::Invite(id) => {
                    if self.invites.get(&id).is_none_or(|invite| invite.by != who) {
                        self.needs(who, name)?;
                    }
                    let by = self.invites.remove(&id).ok_or("There is no such invite.")?.by;
                    self.tell_invites(&by, out);
                }
            },
            "end" => {
                self.needs(who, name)?;
                self.finish(out);
            }
            _ => return Err(format!("The room itself cannot \"{name}\". Ask a thing that can.")),
        }
        Ok(())
    }

    fn needs(&self, who: &str, name: &str) -> Result<(), String> {
        let allowed = self.may(who, None, &May::Ask(name.into()));
        allowed.then_some(()).ok_or_else(|| format!("You need {}'s yes to \"{name}\" in this room.", self.host))
    }

    fn invite(&mut self, by: &str, start: InviteBody) -> Result<(), String> {
        self.needs(by, "invite")?;
        if self.invites.contains_key(&start.id) {
            return Err("There is already an invite with this id.".into());
        }
        if !lasts(start.until, self.now) {
            return Err("That time has already passed.".into());
        }
        let more = (start.see && !self.may(by, None, &May::See)) || (start.say && !self.may(by, None, &May::Say));
        if by != self.host && (more || !start.room.is_empty()) {
            return Err("You cannot let someone do more than you may.".into());
        }
        let theirs = self.invites.values().filter(|invite| invite.by == by).map(|invite| invite.start.size());
        let (total, most) = (start.size() + theirs.sum::<usize>(), self.limits.invite_bytes);
        if total > most {
            return Err(format!("Your open invites would take {total} bytes together. The most is {most}. Close some first."));
        }
        match &start.with {
            _ if by != self.host && start.with.as_deref() != Some(by) => {
                return Err("Whoever you invite comes with you: write your own id as \"with\".".into());
            }
            Some(with) if !self.people.contains_key(with) => return Err(format!("{with} is not known here, so nobody can come with them.")),
            _ => {}
        }
        if let Some(who) = &start.who {
            if self.removed.contains(who) {
                return Err(format!("{who} was removed from this room."));
            }
            if self.people.contains_key(who) {
                return Err(format!("{who} is already known here and needs no invite."));
            }
            // Whoever holds an invite comes in as the person it names, so only the host may name someone twice.
            if by != self.host && self.is_invited(who) {
                return Err(format!("Only {} can invite {who} again.", self.host));
            }
            // An older invite for this name from someone else would let them in as this person.
            self.invites.retain(|_, old| old.start.who.as_ref() != Some(who) || old.by == by);
        }
        self.wake_by(start.until);
        self.invites.insert(start.id.clone(), Invite { by: by.into(), start });
        Ok(())
    }

    fn offer(&mut self, device: &str, who: &str, offer: OfferBody, out: &mut Outcome, news: &mut News) -> Result<(), String> {
        self.needs(who, "offer")?;
        let OfferBody { id, words, open } = offer;
        if self.things.get(&id).is_some_and(|old| old.owner != who) {
            return Err(format!("\"{id}\" is already used by someone else."));
        }
        // Refused rather than making room: someone may be using what is already there.
        let new = Thing::size(&id, &words, self.place_of(Some(&id)));
        self.fits(new + self.things_size(who, Some(&id)))?;
        match self.things.get(&id) {
            Some(old) if old.device != device => {
                let old_device = if self.is_on(old) { vec![old.device.clone()] } else { Vec::new() };
                let running: Vec<u64> =
                    self.asks.iter().filter(|(_, ask)| ask.running && ask.thing == id).map(|(number, _)| *number).collect();
                for number in running {
                    let ask = &self.asks[&number];
                    let (thing, name) = (id.clone(), Some(ask.message.name.clone()));
                    tell(out, old_device.clone(), Told::Stop { thing, who: ask.from.clone(), name, number: Some(number) });
                    self.drop_ask(number, "It moved to another device.", out);
                }
            }
            _ => {}
        }
        match self.things.get_mut(&id) {
            Some(thing) => {
                if thing.device != device {
                    news.watched.insert(id.clone());
                }
                (thing.device, thing.words, thing.open) = (device.into(), words, open);
            }
            None => {
                let (shown, watched) = Default::default();
                let thing = Thing { owner: who.into(), device: device.into(), words, open, place: Place::default(), shown, watched };
                self.things.insert(id.clone(), thing);
            }
        }
        news.things.insert(id);
        Ok(())
    }

    fn things_size(&self, who: &str, except: Option<&str>) -> usize {
        let theirs = self.things.iter().filter(|(id, thing)| thing.owner == who && Some(id.as_str()) != except);
        theirs.map(|(id, thing)| Thing::size(id, &thing.words, Some(&thing.place))).sum()
    }

    fn fits(&self, total: usize) -> Result<(), String> {
        let most = self.limits.things_bytes;
        (total <= most).then_some(()).ok_or_else(|| format!("Your things here would take {total} bytes together. The most is {most}. Nothing was changed."))
    }

    /// Only an owner gives a yes. It cannot be handed on, not even with a yes of their own.
    fn owns(&self, who: &str, about: Option<&str>) -> Result<(), String> {
        match self.owner_of(about) {
            Some(owner) if owner == who => Ok(()),
            _ => Err("Only the owner can decide that.".into()),
        }
    }

    fn yes(&mut self, by: &str, yes: StandingYes, out: &mut Outcome, news: &mut News) -> Result<(), String> {
        let StandingYes { who, about, may, until } = yes;
        self.owns(by, about.as_deref())?;
        if who == by || !self.people.contains_key(&who) {
            return Err(format!("A yes is for someone else who has joined, and \"{who}\" is not."));
        }
        if !lasts(until, self.now) {
            return Err("That time has already passed.".into());
        }
        if let (May::Ask(name), Some(id)) = (&may, &about) {
            let has = self.things[id].place.rules.get(&who).is_some_and(|rule| rule.ask.contains_key(name));
            if !has {
                self.fits(self.things_size(by, None) + who.len() + name.len())?;
            }
        }
        self.wake_by(until);
        let before = self.place_of(about.as_deref()).and_then(|place| place.rules.get(&who)).cloned();
        let rule = self.place_mut(about.as_deref()).rules.entry(who.clone()).or_default();
        match may {
            May::See => rule.see = Some(Ruling::Yes { until }),
            May::Say => rule.say = Some(Ruling::Yes { until }),
            May::Ask(name) => {
                rule.ask.insert(name.clone(), until);
                let fits = |ask: &Ask| !ask.running && ask.from == who && Some(&ask.thing) == about.as_ref() && ask.message.name == name;
                let held: Vec<u64> = self.asks.iter().filter(|(_, ask)| fits(ask)).map(|(number, _)| *number).collect();
                for number in held {
                    if self.is_on(&self.things[&self.asks[&number].thing]) {
                        self.start(number, out);
                    }
                }
            }
        }
        self.note(before, who, about, news);
        Ok(())
    }

    /// Says that someone's rule changed, if it did. Repeating a yes or a no is no news to anyone.
    fn note(&self, before: Option<Rule>, who: String, about: Option<String>, news: &mut News) {
        if self.place_of(about.as_deref()).and_then(|place| place.rules.get(&who)) == before.as_ref() {
            return;
        }
        match about {
            Some(id) => drop(news.pairs.insert((who, id))),
            None => drop(news.people.insert(who)),
        }
    }

    fn yes_to_one(&mut self, by: &str, number: u64, out: &mut Outcome) -> Result<(), String> {
        let ask = self.asks.get(&number).filter(|ask| !ask.running && self.things[&ask.thing].owner == by);
        let ask = ask.ok_or("There is no waiting ask with this number for you to decide.")?;
        if !self.is_on(&self.things[&ask.thing]) {
            return Err("Your device with this on it is not here now.".into());
        }
        self.start(number, out);
        Ok(())
    }

    fn withdraw(&mut self, by: &str, gone: Withdrawal, out: &mut Outcome, news: &mut News) -> Result<(), String> {
        let Withdrawal { who, about, may } = gone;
        self.owns(by, about.as_deref())?;
        if who == by || !self.people.contains_key(&who) {
            return Err(format!("\"{who}\" is not someone you can take this from."));
        }
        let before = self.place_of(about.as_deref()).and_then(|place| place.rules.get(&who)).cloned();
        let rules = &mut self.place_mut(about.as_deref()).rules;
        let rule = rules.entry(who.clone()).or_default();
        match may {
            May::See => rule.see = Some(Ruling::No),
            May::Say => rule.say = Some(Ruling::No),
            May::Ask(name) => {
                rule.ask.remove(&name);
                // An empty rule on a thing is no rule. On the room everyone has one, from their invite.
                if about.is_some() && *rule == Rule::default() {
                    rules.remove(&who);
                }
                if let Some(thing) = &about {
                    self.stop(thing, &who, Some(&name), "The owner said no.", out);
                }
            }
        }
        self.note(before, who, about, news);
        Ok(())
    }

    /// The owner says no to one ask, or stops it; or the asker takes it back.
    fn withdraw_one(&mut self, by: &str, number: u64, out: &mut Outcome) -> Result<(), String> {
        let ask = self.asks.get(&number).ok_or("There is no open ask with this number for you.")?;
        let owner = self.things[&ask.thing].owner.clone();
        if by != owner && by != ask.from {
            return Err("There is no open ask with this number for you.".into());
        }
        let (thing, who, name) = (ask.thing.clone(), ask.from.clone(), Some(ask.message.name.clone()));
        tell(out, self.devices_of(&owner), Told::Stop { thing, who, name, number: Some(number) });
        self.drop_ask(number, if by == owner { "The owner said no." } else { "You took it back." }, out);
        Ok(())
    }

    fn remove_thing(&mut self, id: &str, out: &mut Outcome) {
        let asks: Vec<u64> = self.asks.iter().filter(|(_, ask)| ask.thing == id).map(|(number, _)| *number).collect();
        for number in asks {
            self.drop_ask(number, "It is not here any more.", out);
        }
        for device in self.devices.values_mut() {
            device.watching.remove(id);
        }
        let kept: Vec<(u64, String)> = self.things.get(id).into_iter().flat_map(|thing| &thing.place.said).map(|(at, said)| (*at, said.from.clone())).collect();
        for (at, from) in kept {
            self.let_go(&from, at);
        }
        if let Some(thing) = self.things.remove(id) {
            let to = thing.shown.iter().flat_map(|who| self.devices_of(who)).collect();
            tell(out, to, Told::Gone { thing: id.into() });
        }
    }

    fn remove_person(&mut self, by: &str, who: &str, out: &mut Outcome, news: &mut News) -> Result<(), String> {
        self.needs(by, "remove")?;
        if who == self.host {
            return Err("The host cannot be removed. End the room instead.".into());
        }
        if !self.people.contains_key(who) && !self.is_invited(who) {
            return Err(format!("\"{who}\" is not in this room."));
        }
        // Whoever came with them goes too, and whoever came with those. Each came with one person already here,
        // so nobody is met twice.
        let mut going = vec![who.to_string()];
        let mut next = 0;
        while let Some(with) = going.get(next).cloned() {
            going.extend(self.people.iter().filter(|(_, member)| member.with.as_ref() == Some(&with)).map(|(who, _)| who.clone()));
            next += 1;
        }
        for who in &going {
            self.stop_all_of(who, "You were removed.", out);
            let theirs: Vec<String> = self.things.iter().filter(|(_, thing)| thing.owner == *who).map(|(id, _)| id.clone()).collect();
            for id in theirs {
                self.remove_thing(&id, out);
            }
            let kept: Vec<u64> = self.people.get(who).into_iter().flat_map(|member| member.kept.keys().copied()).collect();
            for at in kept {
                self.let_go(who, at);
            }
        }
        let everyone: Vec<String> = self.devices.keys().cloned().collect();
        let going: BTreeSet<String> = going.into_iter().collect();
        for who in &going {
            tell(out, everyone.clone(), Told::Removed { who: who.clone() });
            for device in self.devices_of(who) {
                self.devices.remove(&device);
                for (id, thing) in &mut self.things {
                    if thing.watched.remove(&device).is_some() {
                        news.watched.insert(id.clone());
                    }
                }
                out.close.push(device);
            }
            self.people.remove(who);
            self.place.rules.remove(who);
            for thing in self.things.values_mut() {
                thing.place.rules.remove(who);
                thing.shown.remove(who);
            }
        }
        let named = |who: &Option<String>| who.as_ref().is_some_and(|who| going.contains(who));
        self.invites.retain(|_, invite| !going.contains(&invite.by) && !named(&invite.start.who) && !named(&invite.start.with));
        self.removed.extend(going);
        self.key_round += 1;
        out.new_key = Some(self.key_round);
        Ok(())
    }

    fn owner_of(&self, about: Option<&str>) -> Option<&str> {
        match about {
            None => Some(&self.host),
            Some(id) => self.things.get(id).map(|thing| thing.owner.as_str()),
        }
    }

    fn place_of(&self, about: Option<&str>) -> Option<&Place> {
        match about {
            None => Some(&self.place),
            Some(id) => self.things.get(id).map(|thing| &thing.place),
        }
    }

    fn place_mut(&mut self, about: Option<&str>) -> &mut Place {
        match about {
            None => &mut self.place,
            Some(id) => &mut self.things.get_mut(id).expect("the caller found it").place,
        }
    }

    /// Whether the device a thing is on is here, and still its owner's.
    fn is_on(&self, thing: &Thing) -> bool {
        self.who_is(&thing.device) == Some(&thing.owner)
    }

    fn is_invited(&self, who: &str) -> bool {
        self.invites.values().any(|invite| invite.start.who.as_deref() == Some(who))
    }

    fn is_here(&self, who: &str) -> bool {
        self.people.get(who).is_some_and(|member| !member.devices.is_empty())
    }

    fn devices_of(&self, who: &str) -> Vec<String> {
        self.people.get(who).into_iter().flat_map(|member| member.devices.iter().cloned()).collect()
    }

    fn devices_that_see(&self, about: Option<&str>, except: &str) -> Vec<String> {
        let here = self.people.iter().filter(|(who, member)| !member.devices.is_empty() && self.may(who, about, &May::See));
        here.flat_map(|(_, member)| &member.devices).filter(|device| *device != except).cloned().collect()
    }

    fn person(&self, who: &str) -> Person {
        let member = &self.people[who];
        Person { id: who.into(), words: member.words.clone(), devices: self.devices_of(who), with: member.with.clone() }
    }

    /// The invites this person may close. The host may close them all.
    fn invites_of(&self, who: &str) -> Vec<Invited> {
        let theirs = self.invites.iter().filter(|(_, invite)| who == self.host || who == invite.by);
        let mut invites: BTreeMap<&str, Invited> = theirs
            .map(|(id, Invite { by, start })| {
                let (who, with) = (start.who.clone(), start.with.clone());
                (id.as_str(), Invited { id: id.clone(), by: by.clone(), who, with, until: start.until, came: Vec::new() })
            })
            .collect();
        for (person, member) in &self.people {
            if let Some(invited) = member.came_by.as_deref().and_then(|id| invites.get_mut(id)) {
                invited.came.push(person.clone());
            }
        }
        invites.into_values().collect()
    }

    fn tell_invites(&self, by: &str, out: &mut Outcome) {
        for who in BTreeSet::from([by, self.host.as_str()]) {
            tell(out, self.devices_of(who), Told::Invites(self.invites_of(who)));
        }
    }

    fn thing_for(&self, who: &str, id: &str, kept: bool) -> ThingView {
        let thing = &self.things[id];
        ThingView {
            id: id.into(),
            owner: thing.owner.clone(),
            device: thing.device.clone(),
            words: thing.words.clone(),
            may_say: self.may(who, Some(id), &May::Say),
            may_ask: thing.place.rules.get(who).map(|rule| rule.ask.clone()).unwrap_or_default(),
            said: kept.then(|| thing.place.said.values().cloned().collect()),
        }
    }
}
