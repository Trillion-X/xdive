use serde::{de::DeserializeOwned, Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;

/// Someone's own words: any JSON, kept as the exact text that came in.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Words(Box<RawValue>);

impl Words {
    pub fn read(text: &str) -> Result<Self, String> {
        serde_json::from_str(text).map(Self).map_err(|e| format!("This is not JSON: {e}"))
    }

    pub fn text(&self) -> &str {
        self.0.get()
    }

    /// Only the room's own operations open their body.
    pub(crate) fn open<T: DeserializeOwned>(&self, name: &str) -> Result<T, String> {
        serde_json::from_str(self.text()).map_err(|e| format!("The room could not read this \"{name}\": {e}"))
    }
}

impl Default for Words {
    fn default() -> Self {
        Self(RawValue::NULL.to_owned())
    }
}

impl From<serde_json::Value> for Words {
    fn from(value: serde_json::Value) -> Self {
        Self(RawValue::from_string(value.to_string()).expect("a JSON value prints as JSON"))
    }
}

impl PartialEq for Words {
    fn eq(&self, other: &Self) -> bool {
        self.text() == other.text()
    }
}

/// What someone sends. Who it is from is not in here: that comes from the checked connection.
/// A field the room does not know is refused, so nobody believes a condition was honoured when it was not.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Message {
    pub id: String,
    /// The thing it is about; none means the room itself.
    #[serde(default)]
    pub about: Option<String>,
    pub name: String,
    /// The sender's claim that they want something done. Without it the message is only something said,
    /// and nobody acts on what is said. See `Told::Do`.
    #[serde(default)]
    pub ask: bool,
    /// For an ask that expects no answer, such as a mouse move. It is done now or refused, never held for later.
    #[serde(default)]
    pub no_answer: bool,
    #[serde(default)]
    pub answers: Option<Answers>,
    /// For an ask: the thing its answer should show on. None means the thing that was asked.
    #[serde(default)]
    pub show: Option<String>,
    /// For an ask or its answer: only the asker is told the answer. Either side can choose this,
    /// and the other cannot undo it.
    #[serde(default)]
    pub private: bool,
    /// For an answer: another piece follows, so the ask goes on. On anything else it means nothing to the room.
    #[serde(default)]
    pub more: bool,
    /// For an ask: the number of an ask of the same person that is running. This is for that one, such as typing
    /// into a program; it starts nothing new. See `Told::Into`.
    #[serde(default)]
    pub into: Option<u64>,
    #[serde(default)]
    pub keep: Option<Keep>,
    #[serde(default)]
    pub body: Words,
}

impl Message {
    pub fn read(text: &str) -> Result<Self, String> {
        serde_json::from_str(text).map_err(|e| format!("This is not a room message: {e}"))
    }

    pub(crate) fn size(&self) -> usize {
        let keep = match &self.keep {
            Some(Keep::As(key) | Keep::Forget(key)) => key.len(),
            None => 0,
        };
        let answers = match &self.answers {
            Some(Answers::Message(id)) => id.len(),
            _ => 0,
        };
        let part = |text: &Option<String>| text.as_ref().map_or(0, String::len);
        self.id.len() + self.name.len() + self.body.text().len() + keep + part(&self.about) + answers + part(&self.show)
    }
}

/// What a message answers: something said, by its id, or an ask, by the number the room gave it.
/// Only the thing's owner can answer an ask.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Answers {
    Message(String),
    Ask(u64),
}

/// Something said can be held for people who come later, under a key of the sender's own.
/// The same key replaces it, so a drawing can change and a cursor keeps only its newest place.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Keep {
    As(String),
    Forget(String),
}

/// The three permissions. An action is whatever name the asker and the thing's owner use for it, matched exactly.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum May {
    See,
    Say,
    Ask(String),
}

/// A field that must be written even when it is `null`. An end left out is refused, never read as "for ever",
/// and a thing left out is never read as the whole room.
fn stated<'de, D: Deserializer<'de>, T: Deserialize<'de>>(from: D) -> Result<Option<T>, D::Error> {
    Option::deserialize(from)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct InviteBody {
    pub id: String,
    /// Who it is for; none is an open link, where the caller gives each newcomer a fresh id.
    #[serde(deserialize_with = "stated")]
    pub who: Option<String>,
    #[serde(default)]
    pub see: bool,
    #[serde(default)]
    pub say: bool,
    /// Whom they come with: when that person is removed, so are they. An AI's person, or whoever brought a friend.
    #[serde(deserialize_with = "stated")]
    pub with: Option<String>,
    /// What they may ask of the room itself from the start, such as offering things.
    #[serde(default)]
    pub room: Vec<String>,
    #[serde(deserialize_with = "stated")]
    pub until: Option<u64>,
}

impl InviteBody {
    pub fn size(&self) -> usize {
        let names = [&self.who, &self.with].into_iter().flatten().chain(&self.room);
        self.id.len() + names.map(String::len).sum::<usize>()
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Open {
    #[serde(default)]
    pub see: bool,
    #[serde(default)]
    pub say: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OfferBody {
    pub id: String,
    #[serde(default)]
    pub words: Words,
    #[serde(default)]
    pub open: Open,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct StandingYes {
    pub who: String,
    #[serde(deserialize_with = "stated")]
    pub about: Option<String>,
    pub may: May,
    #[serde(deserialize_with = "stated")]
    pub until: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Withdrawal {
    pub who: String,
    #[serde(deserialize_with = "stated")]
    pub about: Option<String>,
    pub may: May,
}

/// Names one held or running ask by the number the room gave it. The number is never used twice, so a yes
/// can only ever fit the ask its owner was shown.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OneAsk {
    pub ask: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RemoveBody {
    Who(String),
    Thing(String),
    Invite(String),
}
