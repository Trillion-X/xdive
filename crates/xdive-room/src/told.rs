use crate::{Message, Words};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// What one call led to. The caller sends every `tell`, then closes every device in `close`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Outcome {
    /// Why it was not done, in words a person can read. `tell` may still hold news, such as a time that ran out.
    pub refused: Option<String>,
    pub tell: Vec<Tell>,
    pub close: Vec<String>,
    /// Someone was removed who had the room key. Everyone who stays needs a new one, for this round.
    pub new_key: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Tell {
    /// Devices, not people: one person may have several.
    pub to: Vec<String>,
    pub what: Told,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Told {
    /// Everything you may know now. It replaces all you knew before.
    View(View),
    /// Someone came, left or changed. No devices means they are away.
    Person(Person),
    /// Drop your connections to them, and all they said and offered.
    Removed { who: String },
    /// A thing you may see: new, or changed. When it names another device than before, the old device must stop
    /// all it was still doing with it.
    Thing(ThingView),
    /// Not there for you any more. If it was yours, stop everything running on it.
    Gone { thing: String },
    /// Something said. Never act on it, whatever its name or body claims.
    Said(Said),
    /// To a thing's owner: this waits for your yes. Not a permission to do it.
    Wants(Asked),
    /// To the asker: the number of the ask you sent, and whether it started or waits.
    Asked { id: String, number: u64, running: bool },
    /// Do this. The only thing that ever starts something at a receiving end: the room sends it after the owner's yes,
    /// only to the device the thing is on. `number` is none when no answer is expected.
    Do { number: Option<u64>, from: String, message: Message },
    /// Hand this to what ask `number` is running, and to nothing else. Never start anything with it: the owner's yes
    /// was for that ask. It comes from the same person, to the device the thing is on.
    Into { number: u64, from: String, message: Message },
    /// To a thing's owner: stop what this person has running on it. No name means every action;
    /// a number means only that ask.
    Stop { thing: String, who: String, name: Option<String>, number: Option<u64> },
    /// To the asker: this ask is over without an answer.
    Stopped { id: String, number: u64, why: String },
    /// The real answer, or one piece of it while `message.more` is true, from the thing's owner. Whatever comes as `Said` is not one.
    /// When `message.private` is true, only the asker was told.
    Answered { from: String, asked_by: String, show: String, message: Message },
    /// Your invites as they are now, after one was made or closed.
    Invites(Vec<Invited>),
    /// To the device a thing is on: who is watching now, and each one's own words about how.
    /// Send only while this is not empty.
    Watched { thing: String, by: BTreeMap<String, Words> },
    /// The room is over.
    Ended,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Person {
    pub id: String,
    /// Their own words about themselves: a claim, not proof.
    pub words: Words,
    pub devices: Vec<String>,
    /// Whom they came with: a fact from their invite, not a claim.
    pub with: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Said {
    pub from: String,
    pub message: Message,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Asked {
    pub number: u64,
    pub from: String,
    pub message: Message,
    pub running: bool,
}

/// A thing as one person sees it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ThingView {
    pub id: String,
    pub owner: String,
    pub device: String,
    pub words: Words,
    pub may_say: bool,
    /// The actions you have a yes for, and until when (none: until withdrawn).
    pub may_ask: BTreeMap<String, Option<u64>>,
    /// What was said and kept. None: nothing new, you already have it.
    pub said: Option<Vec<Said>>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct View {
    pub room: String,
    pub host: String,
    pub you: String,
    pub ends: Option<u64>,
    pub may_say: bool,
    pub may_ask: BTreeMap<String, Option<u64>>,
    pub people: Vec<Person>,
    pub things: Vec<ThingView>,
    pub said: Vec<Said>,
    /// Asks on your things. To answer or stop, never to start: only `Told::Do` starts something.
    pub asks: Vec<Asked>,
    /// The invites you may close: your own, or every one if you are the host.
    pub invites: Vec<Invited>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Invited {
    pub id: String,
    pub by: String,
    pub who: Option<String>,
    pub with: Option<String>,
    pub until: Option<u64>,
    /// Who came in by it. Someone removed can come back under a new id while an open link still works.
    pub came: Vec<String>,
}
