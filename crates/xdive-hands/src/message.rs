use crate::Work;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::Arc;

/// An ask as it comes from a guest's page. Every part but the signature is signed, for the purpose `ask`: the name,
/// the number in decimal, the action and the body's text, in this order.
#[derive(Clone, Debug)]
pub struct Signed {
    /// The guest's public key. Compared exactly; what somebody calls themselves is never looked at.
    pub guest: String,
    /// The name `Door::name` gave this page.
    pub name: String,
    /// Counted by the page itself. It never uses one twice.
    pub number: u64,
    pub action: String,
    /// JSON, as the text that was signed. The door reads it once, and everybody after that sees what it read.
    pub body: String,
    pub signature: String,
}

/// An ask the door has checked.
#[derive(Clone, Debug)]
pub struct Ask {
    /// None: the owner's own side.
    pub from: Option<Guest>,
    pub number: u64,
    pub action: String,
    pub body: Value,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Guest {
    pub key: String,
    /// Whose yes they use: their own key, or that of the friend who brought them.
    pub under: String,
    /// Their page.
    pub name: String,
}

impl Ask {
    /// For a hand: the body in the shape it takes. A field it does not know is refused by that shape.
    pub fn read<T: DeserializeOwned>(&self) -> Result<T, Out> {
        T::deserialize(&self.body).map_err(|e| Out::Refused(format!("\"{}\" can't be done like this: {e}", self.action)))
    }
}

/// What the owner's rules say about one ask, with the reason in words a person can read.
#[derive(Clone, Debug, PartialEq)]
pub enum Rule {
    Go,
    /// The owner has to be asked first. The very same ask can be handed in again afterwards, and no other under its
    /// number.
    Ask(String),
    No(String),
}

/// One piece of an answer. Every ask gets exactly one last piece.
#[derive(Clone, Debug, PartialEq)]
pub enum Out {
    Words(Value),
    /// Raw bytes, at most `PIECE` of them, and what they are, such as a program's "output" or a "file".
    Bytes(&'static str, Vec<u8>),
    Done(Value),
    /// Nothing was done.
    Refused(String),
    /// Nothing was done: this page's name is unknown or dead. The page needs a new one, and signs again with it.
    NoName,
    /// Nothing was done: the owner has not said yes to this, or that yes is over.
    NoYes,
    /// Nothing was done, because the owner's rules or the hand itself want the owner asked first.
    Asks(String),
    /// Stopped, or the yes ended. What was already done stays done.
    Stopped,
    Failed(String),
}

impl Out {
    /// Whether there is more to come after this one.
    pub fn more(&self) -> bool {
        matches!(self, Out::Words(_) | Out::Bytes(..))
    }
}

/// One action, described so that a newcomer needs no manual. `takes` is a JSON Schema, which AIs already read.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Can {
    pub name: String,
    pub does: String,
    pub takes: Value,
    pub gives: String,
    pub example: Value,
    /// Done before the call returns, in the order asked, and never waits. Otherwise it gets a thread of its own.
    #[serde(default)]
    pub at_once: bool,
    /// It takes bytes from `Door::feed`. Nobody signs those, so it checks them against what was signed.
    #[serde(default)]
    pub fed: bool,
    /// Facts about this very computer.
    #[serde(default)]
    pub here: Value,
}

/// Something that was started here and can still be seen running, or an ask that is still starting something.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Left {
    pub from: Option<Guest>,
    pub number: u64,
    pub what: Value,
}

/// What an ask will really touch, such as the real path behind a link. An ask that waits for the owner only goes through
/// when this is the same again, so leave out what changes by itself.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Touches {
    pub what: Value,
    /// Why the owner should be asked before this one, whatever their rules say. The same words the next time, or their yes
    /// doesn't fit. It is all the owner reads, so it names what they should judge.
    pub ask_first: Option<String>,
}

impl From<Value> for Touches {
    fn from(what: Value) -> Self {
        Self { what, ask_first: None }
    }
}

/// Something that can do things behind the door. A new kind of hands is one more of these.
pub trait Hand: Send + Sync {
    fn can(&self) -> Vec<Can>;

    /// The rules get `what` with the ask, and then `act` gets the same words: it uses those, and never works them out
    /// again without comparing.
    fn touches(&self, _: &Ask, _: &Work) -> Result<Touches, Out> {
        Ok(Touches::default())
    }

    /// Do one thing. Every effect that lands at one moment goes through `Work::step`; anything long asks
    /// `Work::go_on` between pieces.
    fn act(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out>;

    /// End all that was begun for work that is over, also what outlived its ask, and say what is still there. It never
    /// waits for a step.
    fn stop(&self) -> Vec<Left> {
        Vec::new()
    }

    /// All that was started here and still runs.
    fn left(&self) -> Vec<Left> {
        Vec::new()
    }
}
