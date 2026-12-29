//! What is on the screen, and which thing there somebody means. The app that shows the screen is asked each time, because a
//! list from a moment ago may name what is gone.

use super::line::{on, On};
use super::{make_rpc_envelope, text, who, yes, ComputerRpcHub, NEXT_QUERY_SEQ};
use crate::element_store::{AxElementRecord, AxSnapshotTable};
use crate::look_up::{is_a, kind_of, line, look_up, said, same_thing, says, unclear, For, Found, XDIVE};
use crate::state::{now_unix_ms, ServiceError, ServiceState};
use crate::target_resolver::{load_target_resolver_policy, resolved_target_to_json, AttemptReceipt, ResolvedTarget, ResolverPipeline, TargetResolverPolicy};
use serde_json::{json, Map, Value};
use std::sync::atomic::Ordering;
use std::sync::{mpsc, LazyLock};
use std::thread;
use std::time::{Duration, Instant};

use super::locked::is_locked;

const NOTHING_TO_READ: &str =
    "The names on the screen could not be read. Check that xDive is open on this computer and allowed under Accessibility, then try again.";
const IS_LOCKED: &str = "This computer is locked, so nothing on it can be read or pressed. Go on with what needs no screen, and try again when the person is back.";
/// Why there are no names. Behind the lock screen no program can read them, whatever it is allowed.
pub(super) fn why_nothing(is_locked: bool) -> String {
    if is_locked { IS_LOCKED } else { NOTHING_TO_READ }.to_string()
}
/// How long the app may take to say what is on the screen.
pub(super) const MAY_TAKE: Duration = Duration::from_secs(2);
/// How long it waits for a program that has just been asked for its names, and how often it looks whether they are there.
const NAMES_MAY_TAKE: Duration = Duration::from_secs(5);
const LOOKS_EVERY: Duration = Duration::from_millis(250);
/// How many things one answer lists.
const LISTED: usize = 150;
const LISTED_AS_DATA: usize = 500;
/// How many numbers an AI can use, and for how many AIs they are kept.
const NUMBERS: usize = 1_000;
const READERS: usize = 32;

/// Why there is nothing to touch: what the AI is told, and what was tried.
#[derive(Debug, Default)]
pub(super) struct NoThing {
    pub said: String,
    pub tried: Vec<AttemptReceipt>,
}

impl From<String> for NoThing {
    fn from(said: String) -> Self {
        Self { said, tried: Vec::new() }
    }
}

/// Who asks about the screen, and by which rows it is answered.
#[derive(Clone, Copy)]
pub(super) struct Asking<'a> {
    pub state: &'a ServiceState,
    pub who: &'a str,
    pub policy: &'a TargetResolverPolicy,
}

/// What an AI means, as far as that is known before anybody looks.
pub(super) enum Wanted {
    Name(String),
    /// A thing it was shown, what else it was shown then, and how it calls it.
    Shown { thing: AxElementRecord, others: Vec<AxElementRecord>, called: String },
    /// Only the picture showed it, so it is a place.
    Place(ResolvedTarget),
}

impl Wanted {
    /// This list settles it: the thing is there, or there are several to ask about.
    pub fn is_in(&self, list: &AxSnapshotTable, near: Option<&str>, want: For, policy: &TargetResolverPolicy) -> bool {
        match self {
            Wanted::Name(words) => !matches!(look_up(words, near, want, list, policy), Found::Nothing(_)),
            Wanted::Shown { thing, others, .. } => same_thing(thing, others, list).is_some(),
            Wanted::Place(_) => true,
        }
    }
}

/// The things one AI was shown, each with the number it knows it by. A number means one thing for good: when the screen
/// changed, an old one never presses something new.
#[derive(Default)]
pub(super) struct Shown {
    things: Vec<AxElementRecord>,
    last: u32,
}

impl Shown {
    /// Gives these things of a list their numbers: the one it had, or the next.
    fn number(&mut self, things: &mut [AxElementRecord], list: &AxSnapshotTable) {
        let had: Vec<(u32, usize)> =
            self.things.iter().enumerate().filter_map(|(at, then)| Some((same_thing(then, &self.things, list)?.n, at))).collect();
        for el in things {
            let known = had.iter().find(|(n, _)| *n == el.n).map(|(_, at)| *at);
            el.n = known.map_or(self.last + 1, |at| self.things[at].n);
            self.last = self.last.max(el.n);
            match known {
                Some(at) => self.things[at] = el.clone(),
                None => self.things.push(el.clone()),
            }
        }
        let too_many = self.things.len().saturating_sub(NUMBERS);
        self.things.drain(..too_many);
    }
}

impl ComputerRpcHub {
    /// What is on the screen now: in `app`, else in the one xDive works in, else everywhere in sight. False when the app did
    /// not say, and this is the last it told. While a program only begins to say its names, a window that is called so or a button
    /// of another program would pass for what is meant. So it waits, unless whoever asks has less time than usual.
    pub(super) fn things(&self, app: Option<&str>, may_take: Duration) -> (Option<AxSnapshotTable>, bool) {
        let until = Instant::now() + if may_take < MAY_TAKE { Duration::ZERO } else { NAMES_MAY_TAKE };
        loop {
            let (list, is_now) = self.things_so_far(app, may_take);
            let is_whole = !list.as_ref().is_some_and(|list| list.names_are_coming);
            if is_whole || !is_now || Instant::now() >= until {
                return (list, is_now);
            }
            thread::sleep(LOOKS_EVERY);
        }
    }

    fn things_so_far(&self, app: Option<&str>, may_take: Duration) -> (Option<AxSnapshotTable>, bool) {
        self.live.look(); // whoever wants the names is about to do something there
        let id = format!("ax_{:012}", NEXT_QUERY_SEQ.fetch_add(1, Ordering::Relaxed));
        let (tell, told) = mpsc::channel();
        let until = Instant::now() + may_take; // the next session may be on its way
        let asked = {
            let mut g = self.lock();
            while g.active_session.is_none() && g.a_picture_comes() && Instant::now() < until {
                g = self.frame_cv.wait_timeout(g, until - Instant::now()).unwrap_or_else(|e| e.into_inner()).0;
            }
            let ask = |session: &super::ActiveSessionSlot| {
                session.outbound_tx.send(make_rpc_envelope("ax.query", Some(&session.session_id), json!({ "query_id": id, "app": app }))).is_ok()
            };
            let asked = g.active_session.as_ref().is_some_and(ask);
            g.pending_ax_waiters.insert(id.clone(), tell);
            asked
        };
        let now = if asked { told.recv_timeout(may_take).ok().flatten() } else { None };
        let mut g = self.lock();
        g.pending_ax_waiters.remove(&id);
        let is_now = now.is_some();
        // What xDive last said about itself is no answer about anybody else.
        let fits = |list: &&AxSnapshotTable| is_xdive(app) || !(list.is_one_app && list.elements.iter().any(is_of_xdive));
        (now.or_else(|| g.element_store.latest().filter(fits).cloned()), is_now)
    }

    /// The same, but what is looked for may still be on its way (a menu that opens, a page that loads), so it looks again for
    /// a moment.
    pub(super) fn things_with(&self, app: Option<&str>, policy: &TargetResolverPolicy, is_there: impl Fn(&AxSnapshotTable) -> bool) -> Option<AxSnapshotTable> {
        let until = Instant::now() + Duration::from_millis(policy.ax_retry_window_ms);
        loop {
            let (list, is_now) = self.things(app, MAY_TAKE);
            if !is_now || Instant::now() >= until || list.as_ref().is_some_and(&is_there) {
                return list;
            }
            thread::sleep(Duration::from_millis(policy.ax_poll_interval_ms));
        }
    }

    /// From now on this AI knows these things of a list by these numbers.
    pub(super) fn show(&self, who: &str, things: &mut [AxElementRecord], list: &AxSnapshotTable) {
        let mut g = self.lock();
        let at = g.shown.iter().position(|(name, _)| name == who);
        let mut shown = at.map(|at| g.shown.remove(at).1).unwrap_or_default();
        shown.number(things, list);
        g.shown.push((who.to_string(), shown));
        if g.shown.len() > READERS {
            g.shown.remove(0);
        }
    }

    /// Why the words name no one thing, with numbers this AI can answer with.
    fn question(&self, who: &str, words: &str, found: &Found, list: &AxSnapshotTable, policy: &TargetResolverPolicy) -> Option<String> {
        let mut choices: Vec<AxElementRecord> = found.choices().iter().map(|el| (*el).clone()).collect();
        self.show(who, &mut choices, list);
        unclear(words, &found.about(choices.iter().collect()), list, policy)
    }

    /// The thing an AI means, on the screen as it is now.
    pub(super) fn meant(&self, by: Asking, on: &On, want: For, app: Option<&str>) -> Result<ResolvedTarget, NoThing> {
        let wanted = self.wanted(by.who, on)?;
        let app = match &wanted {
            Wanted::Place(place) => return Ok(place.clone()),
            Wanted::Shown { thing, .. } => thing.app.as_deref(),
            Wanted::Name(_) => app,
        };
        let list = self.things_with(app, by.policy, |list| wanted.is_in(list, None, want, by.policy));
        self.find_in(by, &wanted, None, want, list.as_ref())
    }

    /// What it stands for, as this AI knows it.
    pub(super) fn wanted(&self, who: &str, on: &On) -> Result<Wanted, String> {
        let g = self.lock();
        let known = g.shown.iter().find(|(name, _)| name == who).map_or(&[][..], |(_, shown)| shown.things.as_slice());
        let shown = |thing: &AxElementRecord, others: &[AxElementRecord], called: String| Wanted::Shown { thing: thing.clone(), others: others.to_vec(), called };
        let number = |n: u32| known.iter().find(|el| el.n == n).map(|thing| shown(thing, known, format!("#{n}")));
        match on {
            // "7" alone is the number it was given, unless something it was shown is called that, like a key of a calculator.
            On::Name(words) => {
                let n = words.parse().ok().filter(|_| !known.iter().any(|el| el.display_name() == words));
                Ok(n.and_then(number).unwrap_or_else(|| Wanted::Name(words.clone())))
            }
            On::Number(n) => {
                number(*n).ok_or_else(|| format!("#{n} is no number you were given. Name the thing as you see it, or call xdive_elements for the numbers."))
            }
            On::Row(list, n) => {
                let thing = g.element_store.lookup_element(list, *n).ok_or_else(|| format!("The list {list} is gone. Name the thing as you see it."))?;
                Ok(shown(thing, &[], format!("#{list}:{n}")))
            }
            On::Found(id) => {
                let found = g.resolved_refs.get(id).ok_or_else(|| format!("@{id} is nothing you found lately. Name the thing as you see it."))?;
                Ok(found.thing.as_ref().map_or_else(|| Wanted::Place(found.clone()), |thing| shown(thing, &[], format!("@{id}"))))
            }
            On::Place(x, y) => Err(format!("{x} {y} is a place, not a thing.")),
        }
    }

    /// The thing in a list somebody has already.
    pub(super) fn find_in(&self, by: Asking, wanted: &Wanted, near: Option<&str>, want: For, list: Option<&AxSnapshotTable>) -> Result<ResolvedTarget, NoThing> {
        match wanted {
            Wanted::Place(place) => Ok(place.clone()),
            Wanted::Shown { thing, others, called } => {
                let now = list.and_then(|list| Some(ResolvedTarget::of(called, list, same_thing(thing, others, list)?, "number", 1.0)));
                let gone = || format!("{called} was {}. It is gone, or it moved and can't be told from others like it. Name what you see now.", said(thing, by.policy));
                now.ok_or_else(|| gone().into())
            }
            Wanted::Name(words) => {
                ResolverPipeline::find(words, near, want, list, by.policy, &self.build_live_backend(by.state)).map_err(|tried| {
                    let said = list.and_then(|list| self.question(by.who, words, &look_up(words, near, want, list, by.policy), list, by.policy));
                    NoThing { said: said.unwrap_or_else(|| why_nothing(is_locked())), tried }
                })
            }
        }
    }

    /// `find`: where a thing is: `{target: "Send"}`, `{target: "#7"}`. A name that fits no one thing comes back as that question.
    pub fn op_find(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let target = ["target", "query", "text"].iter().find_map(|key| text(req, key));
        let target = target.ok_or_else(|| ServiceError::BadRequest("Say what to find in target, like \"Send\".".to_string()))?;
        self.may_look(text(req, "app"))?;
        let (who, policy) = (who(req), load_target_resolver_policy());
        Ok(match self.meant(Asking { state, who: &who, policy: &policy }, &on(target), For::Action, text(req, "app")) {
            Ok(found) => resolved_target_to_json(&self.remember(found)),
            Err(NoThing { said, tried }) => json!({ "ok": false, "found": false, "target_query": target, "error": said, "attempts": tried }),
        })
    }

    /// `elements`: what is on the screen, `{app?, role?, query?}`. With `in_words`, as lines an AI reads.
    pub fn op_elements(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        self.may_look(text(req, "app"))?;
        let (who, policy) = (who(req), load_target_resolver_policy());
        if text(req, "mode").is_some_and(|mode| mode.eq_ignore_ascii_case("delta")) {
            return Ok(self.what_changed());
        }
        let may_take = req.get("timeout_ms").and_then(Value::as_u64).map_or(MAY_TAKE, |ms| Duration::from_millis(ms.clamp(50, 15_000)));
        let (list, is_now) = self.things(text(req, "app"), may_take);
        let (role, query) = (text(req, "role"), text(req, "query").or(text(req, "text")));
        let fits = |el: &&AxElementRecord| role.is_none_or(|role| is_a(el, role, &policy)) && query.is_none_or(|words| says(el, words));
        let mut things: Vec<AxElementRecord> = list.iter().flat_map(|list| &list.elements).filter(fits).cloned().collect();
        let count = things.len();
        let in_words = yes(req, "in_words");
        let at_most = if in_words { LISTED } else { LISTED_AS_DATA };
        // What the person points at is never what a long list leaves out.
        if let Some(theirs) = list.as_ref().and_then(|list| under_the_pointer(&things, list)).filter(|theirs| *theirs >= at_most) { things.swap(at_most - 1, theirs); }
        things.truncate(at_most);
        if let Some(list) = &list {
            self.show(&who, &mut things, list);
        }
        if in_words {
            let list = list.ok_or_else(|| ServiceError::BadRequest(why_nothing(is_locked())))?;
            let nothing = || self.nothing_fits(&who, role, query, &list, &policy);
            let is_there = if things.is_empty() { nothing() } else { told(&things, count, &list, is_now, &policy) };
            // In Private mode the list is always about the one app AIs may see.
            let is_about_xdive = is_xdive(text(req, "app")) && list.elements.iter().all(is_of_xdive);
            return Ok(Value::String(if is_about_xdive { format!("{is_there}\n\n{}", ways_in_xdive(query)) } else { is_there }));
        }
        let g = self.lock();
        Ok(json!({
            "ok": true,
            "mode": "snapshot",
            "table_id": list.as_ref().map(|list| &list.table_id),
            "frame_seq": list.as_ref().map_or(0, |list| list.frame_seq),
            "truncated": list.as_ref().is_some_and(|list| list.truncated) || count > things.len(),
            "elements": things.iter().map(|el| el.to_safe_json(&policy.redact_secure_roles)).collect::<Vec<_>>(),
            "count": count,
            "source": if is_now { "live_ws" } else { "cache" },
            "label": g.label,
            "target_app": g.target_app,
            "session_id": g.active_session.as_ref().map(|session| &session.session_id),
        }))
    }

    fn nothing_fits(&self, who: &str, role: Option<&str>, query: Option<&str>, list: &AxSnapshotTable, policy: &TargetResolverPolicy) -> String {
        let close = query.and_then(|words| {
            let found = look_up(words, None, For::Mark { words_first: false }, list, policy);
            let found = if let Found::One(hit) = found { Found::Nothing(vec![hit.thing]) } else { found };
            self.question(who, words, &found, list, policy)
        });
        close.unwrap_or_else(|| match role {
            Some(role) => {
                let mut kinds: Vec<&str> = list.elements.iter().filter_map(|el| kind_of(el, policy)).map(|kind| kind.word.as_str()).collect();
                kinds.sort_unstable();
                kinds.dedup();
                let others = if kinds.is_empty() { String::new() } else { format!(" What is there: {}.", kinds.join(", ")) };
                format!("There is no {role} on the screen now.{others}")
            }
            None => "Nothing on the screen has a name now.".to_string(),
        })
    }

    fn what_changed(&self) -> Value {
        let g = self.lock();
        let (list, delta) = (g.element_store.latest(), g.element_store.latest_delta());
        json!({
            "ok": true,
            "mode": "delta",
            "table_id": list.map(|list| &list.table_id),
            "frame_seq": g.element_store.latest_frame_seq(),
            "truncated": list.is_some_and(|list| list.truncated),
            "unchanged": delta.is_some_and(|delta| delta.unchanged),
            "delta": delta,
        })
    }
}

/// What the person points at: the smallest thing under their pointer.
fn under_the_pointer(things: &[AxElementRecord], list: &AxSnapshotTable) -> Option<usize> {
    let (x, y) = list.persons_pointer?;
    let is_there = |el: &AxElementRecord| (el.x..el.x + el.w).contains(&x) && (el.y..el.y + el.h).contains(&y) && !el.display_name().is_empty();
    (0..things.len()).filter(|nth| is_there(&things[*nth])).min_by_key(|nth| i64::from(things[*nth].w) * i64::from(things[*nth].h))
}

fn is_xdive(app: Option<&str>) -> bool {
    app.is_some_and(|app| app.eq_ignore_ascii_case(XDIVE))
}

fn is_of_xdive(el: &AxElementRecord) -> bool {
    is_xdive(el.app.as_deref())
}

/// Every screen of xDive, how somebody gets there and what is on it, for an AI that leads them. With `query` only those with these words, when
/// there are any.
fn ways_in_xdive(query: Option<&str>) -> String {
    static WAYS: LazyLock<Vec<String>> = LazyLock::new(|| {
        let file: Value = serde_json::from_str(include_str!("../../../../screens-in-this-project.json")).expect("the list of xDive's screens can't be read");
        let way = |screen: &Value| {
            let on_it: Vec<&str> = crate::tours::words("things").iter().filter(|thing| thing["in"] == screen["address"]).filter_map(|thing| thing["query"].as_str()).map(str::trim).collect();
            let on_it = if on_it.is_empty() { String::new() } else { format!(". On it: {}", on_it.join(", ")) };
            Some(format!("- {}: {}{on_it}", screen["title"].as_str()?, screen["opened_by"].as_str()?))
        };
        file["screens"].as_array().into_iter().flatten().filter_map(way).collect()
    });
    let words = query.unwrap_or_default().to_lowercase();
    let fits: Vec<&str> = WAYS.iter().filter(|way| way.to_lowercase().contains(&words)).map(String::as_str).collect();
    let ways = if fits.is_empty() { WAYS.iter().map(String::as_str).collect() } else { fits };
    format!("Only the person presses something in xDive. Where things are in it, and how they get there. What isn't in the list above is on a page that isn't open, or further down on it:\n{}", ways.join("\n"))
}

/// The things as an AI reads them, app by app, the front one first. Above them stands what the person points at, unless it asked for some only.
fn told(things: &[AxElementRecord], count: usize, list: &AxSnapshotTable, is_now: bool, policy: &TargetResolverPolicy) -> String {
    let mut apps: Vec<&Option<String>> = Vec::new();
    for el in things {
        if !apps.contains(&&el.app) {
            apps.push(&el.app);
        }
    }
    let points_at = if is_now && count == list.elements.len() { under_the_pointer(things, list) } else { None };
    let mut out: Vec<String> = points_at.map(|thing| format!("The person's pointer is on this: {}\n", line(&things[thing], policy))).into_iter().collect();
    for app in apps {
        let gap = if out.is_empty() { "" } else { "\n" };
        out.extend(app.iter().map(|app| format!("{gap}{app}:")));
        out.extend(things.iter().filter(|el| el.app == *app).map(|el| line(el, policy)));
    }
    if count > things.len() || list.truncated {
        let or_more = if list.truncated { " or more" } else { "" };
        out.push(format!("\nThese are {} of {count}{or_more} things. To see others, name an app, a role or some words in query.", things.len()));
    }
    if !is_now {
        let ago = (now_unix_ms() - list.ts_ms).max(0) / 1000;
        out.push(format!("\nxDive did not answer now. This is what it saw {ago} seconds ago."));
    }
    out.join("\n")
}
