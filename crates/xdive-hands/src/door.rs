use crate::person::{random_name, signed_text};
use crate::work::Work;
use crate::yes::{Given, Page, Turns, Yes, MOST};
use crate::{lock, Ask, Can, Hand, Left, Out, Rule, Signed, Touches};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{mpsc, Arc, Mutex, OnceLock, Weak};
use std::thread::{self, Thread};
use std::time::{Duration, Instant};

/// Key, purpose, parts and signature: did the holder of this key sign exactly these parts, for this purpose?
pub type Proof = Box<dyn Fn(&str, &str, &[&str], &str) -> bool + Send + Sync>;
/// An ask, and what its hand says it will really touch.
pub type Rules = Box<dyn Fn(&Ask, &Value) -> Rule + Send + Sync>;

/// What the caller brings. The door has no rules of its own.
pub struct Checks {
    /// Called before anything else, and before anything signed is read. `person_signed` is the one for xDive's rooms.
    pub proof: Proof,
    /// The owner's rules. Called before every action that has a yes, and for the owner's own side too.
    pub rules: Rules,
}

/// Everything goes through here. It can end a yes and never give one. Dropping it stops everyone.
pub struct Door {
    inner: Arc<Inner>,
    stop: StopEveryone,
}

/// The only way to give a yes, and to ask without one. Keep it where nothing but the owner's own side can reach it.
pub struct Owner {
    inner: Arc<Inner>,
    stop: StopEveryone,
    /// Under which the owner's own asks are kept. Nobody else hears it.
    name: String,
    /// Counts them.
    own: AtomicU64,
}

/// Stops everyone from any thread, such as the one that hears the stop key. It never waits.
#[derive(Clone)]
pub struct StopEveryone {
    turns: Arc<Turns>,
    inner: Weak<Inner>,
    ender: Thread,
}

impl StopEveryone {
    /// From here on nothing new starts and every yes is gone. What runs is ended by a thread of its own, because the
    /// door's can still be busy with who was stopped before.
    pub fn now(&self) {
        let news = self.turns.stop_everyone();
        let (inner, ender) = (self.inner.clone(), self.ender.clone());
        let act = move || {
            if inner.upgrade().is_some_and(|inner| !inner.end(&inner.over().0, PATIENCE).is_empty()) {
                ender.unpark();
            }
        };
        // Not again and again for a key that is held down. And a guest's programs can take all the room there is.
        if !news || thread::Builder::new().name("xdive-hands-key".into()).spawn(act).is_err() {
            self.ender.unpark();
        }
    }
}

pub(crate) struct Inner {
    checks: Checks,
    can: Vec<Can>,
    hands: Vec<Arc<dyn Hand>>,
    /// Which hand does an action, and where it stands in `can`.
    by_name: BTreeMap<String, (usize, usize)>,
    turns: Arc<Turns>,
    closing: AtomicBool,
    book: Mutex<Book>,
    /// The door's own thread.
    ender: OnceLock<Thread>,
}

#[derive(Default)]
struct Book {
    yeses: Vec<Arc<Given>>,
    /// Each guest's last stop.
    stops: BTreeMap<String, Arc<AtomicU64>>,
    pages: BTreeMap<String, Arc<Page>>,
    /// By the page's name and the ask's number.
    works: BTreeMap<(String, u64), Weak<Work>>,
    tidy_at: usize,
}

/// How long a stop waits for a program that is just being started, or a file that is just taking its place.
const PATIENCE: Duration = Duration::from_secs(1);
/// How long a stop takes at most.
const LONGEST: Duration = Duration::from_millis(1_250);

impl Book {
    fn stop_of(&mut self, guest: &str) -> Arc<AtomicU64> {
        self.stops.entry(guest.into()).or_default().clone()
    }

    /// Drops yeses and pages that ended, and stops that no live yes or running work could still run into.
    fn tidy(&mut self) {
        self.yeses.retain(|given| given.alive());
        self.pages.retain(|_, page| page.live());
        self.works.retain(|_, work| work.strong_count() > 0);
        let yeses = &self.yeses;
        self.stops.retain(|_, stop| Arc::strong_count(stop) > 1 || yeses.iter().any(|given| given.was_before(stop)));
        self.tidy_at = self.works.len() * 2 + 64;
    }

    fn work(&self, name: &str, number: u64) -> Option<Arc<Work>> {
        self.works.get(&(name.into(), number))?.upgrade()
    }
}

impl Door {
    /// Fails when two hands claim the same action.
    pub fn open(checks: Checks, hands: Vec<Arc<dyn Hand>>) -> Result<(Door, Owner), String> {
        let mut can: Vec<Can> = Vec::new();
        let mut by_name = BTreeMap::new();
        for (at, hand) in hands.iter().enumerate() {
            for action in hand.can() {
                if by_name.insert(action.name.clone(), (at, can.len())).is_some() {
                    return Err(format!("Two hands both do \"{}\".", action.name));
                }
                can.push(action);
            }
        }
        let turns = Arc::new(Turns::default());
        let (closing, book, ender) = (AtomicBool::new(false), Mutex::default(), OnceLock::new());
        let inner = Arc::new(Inner { checks, can, hands, by_name, turns: turns.clone(), closing, book, ender });
        let weak = Arc::downgrade(&inner);
        let ender = thread::Builder::new().name("xdive-hands-stop".into()).spawn(move || Inner::end_what_is_over(&weak));
        let ender = ender.map_err(|e| format!("The door could not start: {e}"))?.thread().clone();
        let _ = inner.ender.set(ender.clone());
        let stop = StopEveryone { turns, inner: Arc::downgrade(&inner), ender };
        Ok((Door { inner: inner.clone(), stop: stop.clone() }, Owner { inner, stop, name: random_name()?, own: AtomicU64::new(1) }))
    }

    /// What this computer can do, for a person or an AI that never saw it before.
    pub fn can(&self) -> Value {
        json!({"computer": {"system": std::env::consts::OS, "chip": std::env::consts::ARCH}, "can": self.inner.can})
    }

    /// A name for one open page of this guest, under the yes with this number. It is no secret: it is worth nothing
    /// without their signature. It dies with the yes, or with `gone`.
    pub fn name(&self, yes: u64, guest: &str) -> Result<String, Out> {
        let name = random_name().map_err(Out::Failed)?;
        let mut book = lock(&self.inner.book);
        book.tidy();
        let given = book.yeses.iter().find(|given| given.number == yes).cloned().ok_or(Out::NoYes)?;
        let stop = book.stop_of(guest);
        let page = given.page(guest, name.clone(), stop).ok_or(Out::NoYes)?;
        if book.pages.values().filter(|page| page.guest.key == guest).count() >= MOST {
            return Err(Out::Refused(format!("Nobody can have more than {MOST} pages open.")));
        }
        book.pages.insert(name.clone(), Arc::new(page));
        Ok(name)
    }

    /// That page is closed. Its name is dead, and what it still waited for is stopped. Whoever it brought stays, and so
    /// does what outlived its ask.
    pub fn gone(&self, name: &str) -> Vec<Left> {
        let works: Vec<_> = {
            let mut book = lock(&self.inner.book);
            if let Some(page) = book.pages.remove(name) {
                page.closed.store(true, SeqCst);
            }
            let all = book.works.iter().filter(|((of, _), _)| of == name).filter_map(|(_, work)| work.upgrade());
            all.filter(|work| !work.ended()).collect()
        };
        self.inner.stop_these(works)
    }

    /// A guest vouches for another key, such as their AI's, which can then have names of its own under the same yes. They
    /// signed the name of their page and that key, for the purpose `brings`. It lasts as long as the yes, also when
    /// that page is closed. Gives the number of the yes, for `name`.
    pub fn brings(&self, guest: &str, name: &str, key: &str, signature: &str) -> Result<u64, Out> {
        let page = self.inner.signed(guest, "brings", &[name, key], signature)?;
        let given = &page.given;
        if guest != given.yes.guest || guest == key {
            return Err(Out::Refused("Only the one who was given the yes can bring somebody else.".into()));
        }
        if !given.yes.and_theirs {
            return Err(Out::NoYes);
        }
        let book = lock(&self.inner.book);
        given.bring(&page, key, |key| book.stops.get(key).is_some_and(|stop| given.was_before(stop)))?;
        Ok(given.number)
    }

    /// They take it back, signed the same way for the purpose `leaves`. All that key does under this yes ends. Only a
    /// page named after this can bring it in again.
    pub fn leaves(&self, guest: &str, name: &str, key: &str, signature: &str) -> Result<Vec<Left>, Out> {
        let page = self.inner.signed(guest, "leaves", &[name, key], signature)?;
        if guest != page.given.yes.guest {
            return Err(Out::Refused("Only the one who brought somebody can take that back.".into()));
        }
        page.given.take_out(key);
        Ok(self.inner.sweep())
    }

    /// Do one thing, or refuse it. The answer comes in pieces; dropping it before its end stops this ask.
    pub fn ask(&self, signed: Signed) -> Answer {
        let number = signed.number;
        self.inner.answer(number, self.inner.check(signed).and_then(|(page, ask, text)| Inner::begin(&self.inner, page, ask, &text)))
    }

    /// Gives a running ask the bytes it waits for, such as those of a file. Nobody signs them: whoever takes them
    /// checks them against what was signed. Waits while it is behind, so call this on the guest's own line.
    pub fn feed(&self, name: &str, number: u64, bytes: Vec<u8>) -> Result<(), String> {
        let work = self.inner.running(name, number).filter(|work| work.fed);
        work.ok_or("Nothing is waiting for bytes under this number.")?.feed(bytes, true)
    }

    /// Ends all this guest does, and what those they brought do under the same yes, and takes back every yes they
    /// have. Somebody they brought is stopped the same way, by their own key. This is back within about a second. Then
    /// nothing more can start or land but what it names. The door's own thread goes on until that is gone too.
    pub fn stop(&self, guest: &str) -> Vec<Left> {
        let stop = lock(&self.inner.book).stop_of(guest);
        self.inner.turns.stop(&stop);
        drop(stop);
        self.inner.sweep()
    }

    /// `StopEveryone::now`, and then the same wait as `stop`.
    pub fn stop_everyone(&self) -> Vec<Left> {
        self.inner.turns.stop_everyone();
        self.inner.sweep()
    }

    pub fn stopper(&self) -> StopEveryone {
        self.stop.clone()
    }

    /// Ends one ask and all it started, also when its answer was already over. The yes stays.
    pub fn stop_one(&self, name: &str, number: u64) -> Vec<Left> {
        let work = lock(&self.inner.book).work(name, number);
        work.map_or_else(Vec::new, |work| self.inner.stop_these(vec![work]))
    }

    /// Ends every yes that was for this call.
    pub fn call_over(&self, call: &str) -> Vec<Left> {
        for given in &lock(&self.inner.book).yeses {
            if matches!(&given.yes.until, crate::Until::Call(name) if name == call) {
                given.take_back();
            }
        }
        self.inner.sweep()
    }

    /// Everything that was started here and can still be seen running.
    pub fn left(&self) -> Vec<Left> {
        self.inner.all_hands(|hand| hand.left())
    }
}

impl Drop for Door {
    fn drop(&mut self) {
        self.inner.closing.store(true, SeqCst);
        self.stop_everyone();
        self.stop.ender.unpark();
    }
}

impl Owner {
    /// Call this only after the owner's own hand said so. It adds to what the guest already may. Gives the number that
    /// `Door::name` wants.
    pub fn yes(&self, yes: Yes) -> u64 {
        let mut book = lock(&self.inner.book);
        book.tidy();
        let stop = book.stop_of(&yes.guest);
        let given = Given::new(yes, self.inner.turns.clone(), stop);
        let number = given.number;
        book.yeses.push(Arc::new(given));
        // The door's thread has to know when to wake up for its end.
        self.stop.ender.unpark();
        number
    }

    /// The owner says yes to one ask that `Out::Asks` was the answer to, for the reason `why` that they were shown. It goes
    /// through once, when the very same comes again within a minute and still touches the same. Only this says so: a guest
    /// can send the same ask twice too. False: it doesn't wait any more, or for another reason by now. Then the owner has to be asked
    /// again.
    pub fn yes_to(&self, name: &str, number: u64, why: &str) -> bool {
        lock(&self.inner.book).pages.get(name).is_some_and(|page| page.live() && page.owner_says_yes(number, why))
    }

    /// The owner's own side, such as the undo button in the app. It needs no yes, number or signature, and is told to
    /// the rules, and stopped, like any other ask. Nobody asks them whether they are sure.
    pub fn ask(&self, action: &str, body: Value) -> Answer {
        let number = self.own.fetch_add(1, SeqCst);
        let yes = Yes { guest: String::new(), may: crate::May::Anything, and_theirs: false, asks_nothing: false, until: crate::Until::Stopped };
        let given = Arc::new(Given::new(yes, self.inner.turns.clone(), Arc::default()));
        let ask = Ask { from: None, number, action: action.into(), body };
        let page = given.page("", self.name.clone(), Arc::default()).ok_or(Out::Stopped);
        self.inner.answer(number, page.and_then(|page| Inner::begin(&self.inner, Arc::new(page), ask, &[])))
    }
}

/// Something in a hand, so that a fault there takes nothing else with it.
fn guarded<T>(act: impl FnOnce() -> Result<T, Out>) -> Result<T, Out> {
    catch_unwind(AssertUnwindSafe(act)).unwrap_or_else(|_| Err(Out::Failed("Something in here broke. That is a fault in xDive.".into())))
}

impl Inner {
    /// Is this signed by them, and is that name their live page?
    fn signed(&self, guest: &str, purpose: &str, about: &[&str], signature: &str) -> Result<Arc<Page>, Out> {
        if !(self.checks.proof)(guest, purpose, about, signature) {
            return Err(Out::Refused("This is not signed by them.".into()));
        }
        let page = lock(&self.book).pages.get(about[0]).cloned();
        page.filter(|page| page.guest.key == guest && page.live()).ok_or(Out::NoName)
    }

    fn check(&self, signed: Signed) -> Result<(Arc<Page>, Ask, Vec<u8>), Out> {
        let Signed { guest, name, number, action, body, signature } = signed;
        let about = [&*name, &number.to_string(), &action, &body];
        let page = self.signed(&guest, "ask", &about, &signature)?;
        if !page.may(&action) {
            return Err(Out::NoYes);
        }
        let text = signed_text("ask", &about);
        let body = serde_json::from_str(&body).map_err(|e| Out::Refused(format!("This is not JSON: {e}")))?;
        Ok((page.clone(), Ask { from: Some(page.guest.clone()), number, action, body }, text))
    }

    fn begin(inner: &Arc<Self>, page: Arc<Page>, ask: Ask, text: &[u8]) -> Result<Arc<Work>, Out> {
        if inner.closing.load(SeqCst) {
            return Err(Out::Stopped);
        }
        let Some(&(hand, can)) = inner.by_name.get(&ask.action) else {
            let names: Vec<_> = inner.by_name.keys().map(String::as_str).collect();
            return Err(Out::Refused(format!("This computer can't do that. It can: {}.", names.join(", "))));
        };
        let (hand, can) = (inner.hands[hand].clone(), &inner.can[can]);
        let waited = page.first_time(ask.number, text)?;
        let work = Arc::new(Work::new(ask.from.clone(), ask.number, page.clone(), Arc::downgrade(inner), can.fed));
        {
            // Before the rules are asked, so that every stop finds it from here on.
            let mut book = lock(&inner.book);
            if book.works.len() >= book.tidy_at {
                book.tidy();
            }
            book.works.insert((page.guest.name.clone(), ask.number), Arc::downgrade(&work));
        }
        if page.closed.load(SeqCst) {
            return Err(Out::NoName);
        }
        let Touches { what, ask_first } = guarded(|| hand.touches(&ask, &work))?;
        let rule = match (inner.checks.rules)(&ask, &what) {
            Rule::Go => None,
            Rule::Ask(why) => Some(why),
            Rule::No(why) => return Err(Out::Refused(why)),
        };
        let whys: Vec<_> = rule.into_iter().chain(ask_first.filter(|_| !page.given.yes.asks_nothing)).collect();
        let why = whys.join(" ");
        if ask.from.is_some() && !whys.is_empty() && !waited.is_some_and(|waited| waited.yes_to(&why, &what)) {
            page.waits(ask.number, text, why.clone(), what)?;
            return Err(Out::Asks(why));
        }
        work.go_on()?;
        work.started(what);
        let doing = work.clone();
        let act = move || doing.finish(guarded(|| hand.act(&ask, doing.touches(), &doing)).map_or_else(|end| end, Out::Done));
        if can.at_once {
            act();
        } else if let Err(e) = thread::Builder::new().name("xdive-hands-ask".into()).spawn(act) {
            work.finish(Out::Failed(format!("This computer is too busy: {e}")));
        }
        Ok(work)
    }

    fn answer(self: &Arc<Self>, number: u64, begun: Result<Arc<Work>, Out>) -> Answer {
        let (work, refusal) = match begun {
            Ok(work) => (Some(work), None),
            Err(why) => (None, Some(why)),
        };
        Answer { number, work, refusal, inner: self.clone() }
    }

    pub fn running(&self, name: &str, number: u64) -> Option<Arc<Work>> {
        lock(&self.book).work(name, number).filter(|work| work.is_started() && !work.over() && !work.ended())
    }

    /// Ends all that is over, and says when to look again.
    fn over(&self) -> (Vec<Arc<Work>>, Option<Duration>) {
        // One look for both, so that nothing can end unseen in between.
        let mut book = lock(&self.book);
        book.tidy();
        let (over, on): (Vec<_>, Vec<_>) = book.works.values().filter_map(Weak::upgrade).partition(|work| work.over());
        let ends = book.yeses.iter().filter_map(|given| given.left()).chain(on.iter().filter_map(|work| work.left_of_yes()));
        (over, ends.min())
    }

    fn sweep(self: &Arc<Self>) -> Vec<Left> {
        self.end_in_time(self.over().0)
    }

    fn stop_these(self: &Arc<Self>, works: Vec<Arc<Work>>) -> Vec<Left> {
        works.iter().for_each(|work| work.stop_alone());
        self.end_in_time(works)
    }

    /// Beside whoever stops, because the system itself can take seconds to answer while a guest keeps it busy.
    fn end_in_time(self: &Arc<Self>, over: Vec<Arc<Work>>) -> Vec<Left> {
        if over.is_empty() {
            return Vec::new();
        }
        let until = Instant::now() + LONGEST;
        let wake = || self.ender.get().into_iter().for_each(Thread::unpark);
        let (say, heard) = mpsc::channel();
        let begin = || {
            let (door, all, say) = (self.clone(), over.clone(), say.clone());
            thread::Builder::new().name("xdive-hands-end".into()).spawn(move || say.send(door.end(&all, PATIENCE)))
        };
        // A guest's programs can take all the room there is, until the door's own thread has ended some.
        while begin().is_err() && Instant::now() < until {
            wake();
            thread::sleep(Duration::from_millis(1));
        }
        let left = heard.recv_timeout(until.saturating_duration_since(Instant::now()));
        let left = left.unwrap_or_else(|_| over.iter().map(|work| work.left(json!({"still_ending": work.touches()}))).collect());
        if !left.is_empty() {
            wake();
        }
        left
    }

    /// Once at once, so that one slow step holds up nobody, and once more if a step had begun. A step that takes longer
    /// than `patience` is told, and its own thread ends what comes of it, and says how it went.
    fn end(&self, over: &[Arc<Work>], patience: Duration) -> Vec<Left> {
        if over.is_empty() {
            return Vec::new();
        }
        over.iter().filter(|work| !work.ended()).for_each(|work| work.wake());
        let now = Instant::now();
        let begun = over.iter().any(|work| !work.step_is_over(now));
        let mut left = self.all_hands(|hand| hand.stop());
        let until = now + patience;
        let (done, still): (Vec<_>, Vec<_>) = over.iter().partition(|work| work.step_is_over(until));
        if begun {
            left = self.all_hands(|hand| hand.stop());
        }
        left.extend(still.iter().map(|work| work.left(json!({"still_starting": work.touches()}))));
        done.iter().for_each(|work| work.finish(Out::Stopped));
        left
    }

    /// A hand that breaks here must not stop the others from ending what they began, now or the next time.
    fn all_hands(&self, act: impl Fn(&dyn Hand) -> Vec<Left>) -> Vec<Left> {
        let broke = |_| vec![Left { from: None, number: 0, what: json!("One of xDive's hands broke, so something can still be running.") }];
        self.hands.iter().flat_map(|hand| catch_unwind(AssertUnwindSafe(|| act(&**hand))).unwrap_or_else(broke)).collect()
    }

    /// The door's own thread. It never waits for a step, so the next stop finds it ready. While something is left it goes
    /// on, sooner at first and at last once a second, also when the door is gone.
    fn end_what_is_over(inner: &Weak<Self>) {
        let second = Duration::from_secs(1);
        while let Some(inner) = inner.upgrade() {
            let mut again = Duration::from_millis(1);
            let next = loop {
                let (over, next) = inner.over();
                let left = inner.end(&over, Duration::ZERO);
                if left.is_empty() {
                    break next;
                }
                thread::park_timeout(next.map_or(again, |next| next.min(again)));
                again = second.min(again * 2);
            };
            if inner.closing.load(SeqCst) {
                return;
            }
            drop(inner);
            match next {
                // A computer that sleeps stops this clock too, so it looks again at least every second.
                Some(wait) => thread::park_timeout(wait.min(second)),
                None => thread::park(),
            }
        }
    }
}

/// The answer to one ask, piece by piece. The last piece is the one whose `Out::more` is false.
pub struct Answer {
    pub number: u64,
    work: Option<Arc<Work>>,
    refusal: Option<Out>,
    inner: Arc<Inner>,
}

impl Iterator for Answer {
    type Item = Out;

    /// Waits for the next piece. Whatever is not taken slows down whoever makes it.
    fn next(&mut self) -> Option<Out> {
        self.work.as_ref().map_or_else(|| self.refusal.take(), |work| work.hear())
    }
}

impl Drop for Answer {
    fn drop(&mut self) {
        if let Some(work) = self.work.take().filter(|work| !work.ended()) {
            self.inner.stop_these(vec![work]);
        }
    }
}
