use crate::{lock, Guest, Out};
use ring::digest::{digest, SHA256};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

/// Every yes and every stop takes the next number from one counter. A yes is dead once a stop that covers it has a
/// higher number, so raising one number takes back the yes and ends all work done under it.
#[derive(Default)]
pub(crate) struct Turns {
    count: AtomicU64,
    /// The number of the newest yes.
    yes: AtomicU64,
    everyone: AtomicU64,
}

impl Turns {
    pub fn next(&self) -> u64 {
        self.count.fetch_add(1, SeqCst) + 1
    }

    pub fn next_yes(&self) -> u64 {
        let now = self.next();
        self.yes.fetch_max(now, SeqCst);
        now
    }

    /// Never waits for anything. False: whoever had a yes was stopped by an earlier one of these.
    pub fn stop_everyone(&self) -> bool {
        self.everyone.fetch_max(self.next(), SeqCst) < self.yes.load(SeqCst)
    }

    pub fn stop(&self, guest: &AtomicU64) {
        guest.fetch_max(self.next(), SeqCst);
    }
}

/// What the owner allows one guest.
#[derive(Clone, Debug, PartialEq)]
pub struct Yes {
    /// Their public key.
    pub guest: String,
    pub may: May,
    /// They may bring others in under it, such as their AIs.
    pub and_theirs: bool,
    /// "Do anything": a hand's own wish to ask the owner first is passed over. The rules still count.
    pub asks_nothing: bool,
    pub until: Until,
}

#[derive(Clone, Debug, PartialEq)]
pub enum May {
    /// Every action, also ones added later.
    Anything,
    Only(BTreeSet<String>),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Until {
    Time(SystemTime),
    /// The call with this name, which the caller ends with `Door::call_over`.
    Call(String),
    Stopped,
}

/// The most pages one key can have open, and the most keys one guest can bring.
pub(crate) const MOST: usize = 32;

/// The owner's yes to one ask is worth this long. Else the guest could choose the moment.
const ONE_YES: Duration = Duration::from_secs(60);

/// An end by the calendar and by elapsed time, whichever comes first, so that turning the clock back gives nobody longer.
struct End {
    at: SystemTime,
    /// None: too far off for this clock.
    by: Option<Instant>,
}

impl End {
    fn new(at: SystemTime) -> Self {
        Self { at, by: Instant::now().checked_add(at.duration_since(SystemTime::now()).unwrap_or_default()) }
    }

    fn left(&self) -> Duration {
        let clock = self.at.duration_since(SystemTime::now()).unwrap_or_default();
        self.by.map_or(clock, |by| clock.min(by.saturating_duration_since(Instant::now())))
    }
}

pub(crate) struct Given {
    pub yes: Yes,
    pub number: u64,
    ends: Option<End>,
    taken_back: AtomicBool,
    turns: Arc<Turns>,
    guest: Arc<AtomicU64>,
    brought: Mutex<Brought>,
}

#[derive(Default)]
struct Brought {
    /// Each key that is in, and what tells its pages that it was taken back.
    inside: BTreeMap<String, Arc<AtomicBool>>,
    /// When anybody was last taken back. Only a page named after that can bring somebody in.
    last_out: u64,
}

impl Given {
    pub fn new(yes: Yes, turns: Arc<Turns>, guest: Arc<AtomicU64>) -> Self {
        let ends = match yes.until {
            Until::Time(at) => Some(End::new(at)),
            _ => None,
        };
        let number = turns.next_yes();
        Self { yes, number, ends, taken_back: AtomicBool::new(false), turns, guest, brought: Mutex::default() }
    }

    /// `asker` is the last stop of whoever asks: the guest, or someone they brought.
    fn live(&self, asker: &AtomicU64) -> bool {
        let stopped = [&self.turns.everyone, &self.guest, asker].into_iter().any(|stop| self.was_before(stop));
        !stopped && !self.taken_back.load(SeqCst) && self.left().is_none_or(|left| !left.is_zero())
    }

    pub fn alive(&self) -> bool {
        self.live(&self.guest)
    }

    pub fn left(&self) -> Option<Duration> {
        self.ends.as_ref().map(End::left)
    }

    pub fn was_before(&self, stop: &AtomicU64) -> bool {
        self.number < stop.load(SeqCst)
    }

    pub fn take_back(&self) {
        self.taken_back.store(true, SeqCst);
    }

    /// A page of this key under this yes. None: the yes is over, or does not cover them.
    pub fn page(self: &Arc<Self>, key: &str, name: String, stop: Arc<AtomicU64>) -> Option<Page> {
        let out = if key == self.yes.guest { Arc::default() } else { lock(&self.brought).inside.get(key)?.clone() };
        let guest = Guest { key: key.into(), under: self.yes.guest.clone(), name };
        let page = Page { guest, given: self.clone(), born: self.turns.next(), stop, out, closed: AtomicBool::new(false), seen: Mutex::default() };
        page.live().then_some(page)
    }

    /// `page` vouches for `key`. `stopped` tells of a key whether the owner stopped it since this yes.
    pub fn bring(&self, page: &Page, key: &str, stopped: impl Fn(&str) -> bool) -> Result<(), Out> {
        if stopped(key) {
            return Err(Out::NoYes);
        }
        let mut brought = lock(&self.brought);
        if brought.inside.contains_key(key) {
            return Ok(());
        }
        if page.born < brought.last_out {
            return Err(Out::NoName);
        }
        brought.inside.retain(|key, _| !stopped(key));
        if brought.inside.len() >= MOST {
            return Err(Out::Refused(format!("Nobody can bring more than {MOST}.")));
        }
        brought.inside.insert(key.into(), Arc::default());
        Ok(())
    }

    pub fn take_out(&self, key: &str) {
        let mut brought = lock(&self.brought);
        let Some(out) = brought.inside.remove(key) else { return };
        out.store(true, SeqCst);
        brought.last_out = self.turns.next();
    }
}

/// One open page of one guest, under one yes. What it asked before is remembered here and goes with it.
pub(crate) struct Page {
    pub guest: Guest,
    pub given: Arc<Given>,
    born: u64,
    /// The last stop of its guest.
    stop: Arc<AtomicU64>,
    /// Whoever brought its guest took them back.
    out: Arc<AtomicBool>,
    /// Nobody has it open any more.
    pub closed: AtomicBool,
    seen: Mutex<Seen>,
}

/// The highest numbers a page used. What is lower than all of them counts as used too, so this stays small and an ask
/// that comes again still finds nothing.
#[derive(Default)]
struct Seen {
    numbers: BTreeSet<u64>,
    below: Option<u64>,
    /// Asks that wait for the owner.
    waiting: BTreeMap<u64, Waits>,
}

pub(crate) struct Waits {
    /// The fingerprint of exactly what was signed.
    signed: Vec<u8>,
    /// Why the owner is asked.
    why: String,
    touches: Value,
    /// Until when the owner's yes counts.
    yes: Option<End>,
}

impl Waits {
    /// Whether the owner said yes to exactly this.
    pub fn yes_to(&self, why: &str, touches: &Value) -> bool {
        self.yes.as_ref().is_some_and(|end| !end.left().is_zero()) && self.why == why && self.touches == *touches
    }
}

const REMEMBERED: usize = 1_024;

impl Page {
    pub fn live(&self) -> bool {
        self.given.live(&self.stop) && !self.out.load(SeqCst)
    }

    pub fn may(&self, action: &str) -> bool {
        match &self.given.yes.may {
            May::Anything => true,
            May::Only(actions) => actions.contains(action),
        }
    }

    /// An ask runs once. One that waited for the owner comes again, and then it has to be the very same. Gives
    /// what it waited for.
    pub fn first_time(&self, number: u64, signed: &[u8]) -> Result<Option<Waits>, Out> {
        let mut seen = lock(&self.seen);
        if let Some(waits) = seen.waiting.get(&number) {
            if waits.signed != digest(&SHA256, signed).as_ref() {
                return Err(Out::Refused("Another ask waits for the owner under this number.".into()));
            }
            return Ok(seen.waiting.remove(&number));
        }
        if Some(number) <= seen.below || !seen.numbers.insert(number) {
            return Err(Out::Refused("This ask was here before, or is older than all that are remembered.".into()));
        }
        if seen.numbers.len() > REMEMBERED {
            seen.below = seen.numbers.pop_first();
        }
        Ok(None)
    }

    pub fn waits(&self, number: u64, signed: &[u8], why: String, touches: Value) -> Result<(), Out> {
        let mut seen = lock(&self.seen);
        if seen.waiting.len() >= REMEMBERED {
            return Err(Out::Refused("Too many asks wait for the owner already.".into()));
        }
        seen.waiting.insert(number, Waits { signed: digest(&SHA256, signed).as_ref().into(), why, touches, yes: None });
        Ok(())
    }

    /// False: nothing waits under this number for this reason.
    pub fn owner_says_yes(&self, number: u64, why: &str) -> bool {
        lock(&self.seen).waiting.get_mut(&number).filter(|waits| waits.why == why).map(|waits| waits.yes = Some(End::new(SystemTime::now() + ONE_YES))).is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a clock turned back by an hour looks like: by the calendar there is an hour left, by elapsed time nothing.
    #[test]
    fn turning_the_clock_back_gives_nobody_longer() {
        let yes = Yes { guest: "sam".into(), may: May::Anything, and_theirs: false, asks_nothing: false, until: Until::Time(SystemTime::now() + Duration::from_secs(3600)) };
        let mut given = Given::new(yes, Arc::default(), Arc::default());
        assert!(given.alive());
        given.ends.as_mut().unwrap().by = Some(Instant::now());
        assert!(!given.alive());
    }

    #[test]
    fn a_yes_to_one_ask_is_worth_a_minute() {
        let yes = Yes { guest: "sam".into(), may: May::Anything, and_theirs: false, asks_nothing: false, until: Until::Stopped };
        let page = Arc::new(Given::new(yes, Arc::default(), Arc::default())).page("sam", "page".into(), Arc::default()).unwrap();
        for late in [false, true] {
            page.waits(1, b"signed", "why".into(), Value::Null).unwrap();
            assert!(page.owner_says_yes(1, "why"));
            if let Some(end) = lock(&page.seen).waiting.get_mut(&1).unwrap().yes.as_mut() {
                assert!(end.left() > Duration::from_secs(50) && end.left() <= Duration::from_secs(60));
                // What the clocks show a minute later.
                end.at = if late { SystemTime::now() } else { end.at };
            }
            assert_eq!(page.first_time(1, b"signed").unwrap().unwrap().yes_to("why", &Value::Null), !late);
        }
    }

    /// Two fingers, two keyboards: whoever comes second has nothing left to end.
    #[test]
    fn of_all_who_stop_everyone_at_the_same_moment_one_is_the_first() {
        let turns = Turns::default();
        let together = std::sync::Barrier::new(4);
        let (first, wrong) = (AtomicU64::new(0), AtomicU64::new(0));
        let press = |who| {
            for _ in 0..5_000 {
                if who == 0 {
                    turns.next_yes();
                }
                together.wait();
                first.fetch_add(turns.stop_everyone().into(), SeqCst);
                together.wait();
                if who == 0 {
                    wrong.fetch_add((first.swap(0, SeqCst) != 1).into(), SeqCst);
                }
                together.wait();
            }
        };
        std::thread::scope(|scope| (0..4).for_each(|who| drop(scope.spawn(move || press(who)))));
        assert_eq!(wrong.into_inner(), 0);
    }
}
