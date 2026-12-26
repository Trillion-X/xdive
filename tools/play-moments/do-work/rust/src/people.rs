//! The words of a row as people read them: who is who, and no holes where nobody knows.

use serde_json::Value;

use crate::data::{Data, ME};
use crate::fill::{capital, fill_text, in_words, names_in_words, Look};

pub struct Reader<'a> {
    pub data: &'a Data,
    pub row: &'a Value,
    /// What the person at this computer is called, when somebody said.
    pub my_name: Option<&'a str>,
    /// On a board every one of a list has its own line.
    pub lines: bool,
}

impl Reader<'_> {
    pub fn read(&self, text: &str, look: Look) -> String {
        fill_text(text, &|name, starts| match look(name).map(|known| self.words(&known)).filter(|words| !words.is_empty()) {
            // Our own word starts a sentence with a capital. A name is written as its owner writes it.
            None => self.nobody(name).map(|word| if starts { capital(word) } else { word.to_string() }),
            known => known,
        })
    }

    fn words(&self, known: &Value) -> String {
        match known {
            Value::String(word) => self.name(word),
            Value::Array(list) => {
                let names: Vec<String> = list.iter().map(|one| self.words(one)).collect();
                if self.lines { names.join("\n") } else { names_in_words(&names, self.data.word("and"), self.data.word("more")) }
            }
            // Everybody's number, side by side: the person here first, the others by name.
            Value::Object(people) => {
                let (me, others): (Vec<_>, Vec<_>) = people.iter().partition(|(who, _)| *who == ME);
                let all: Vec<String> = me.into_iter().chain(others).map(|(who, held)| format!("{} {}", self.name(who), in_words(held))).collect();
                all.join(if self.lines { "\n" } else { ", " })
            }
            plain => in_words(plain),
        }
    }

    fn name(&self, word: &str) -> String {
        if word == ME {
            return self.my_name.unwrap_or(self.data.word("You")).to_string();
        }
        // `picture:soap-bubble` is "a soap bubble". An emoji nobody has drawn is itself.
        let Some((kind, id)) = word.split_once(':') else { return word.into() };
        let piece = self.data.row_of(kind, id).and_then(|row| row["words"].as_str().or(row["name"].as_str())).map(|words| {
            let mut letters = words.chars();
            letters.next().into_iter().flat_map(char::to_lowercase).chain(letters).collect()
        });
        piece.unwrap_or_else(|| if kind == "picture" { id } else { word }.into())
    }

    /// What stands where nobody knows who it is: "Somebody is at the door."
    fn nobody(&self, name: &str) -> Option<&str> {
        let (several, two) = (self.row["who"] == "together", self.row["people"][1] == 2);
        let word = match name {
            "names" if several && two => "you and a friend",
            "names" if several => "you and your friends",
            "others" if two => "a friend",
            "others" => "your friends",
            "name" | "names" | "from" => "somebody",
            _ => return None,
        };
        Some(self.data.word(word))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn read(row: Value, text: &str, known: Value) -> String {
        let mut data = Data::default();
        data.add(&json!({ "pictures": { "soap-bubble": { "words": "A soap bubble" } } }));
        Reader { data: &data, row: &row, my_name: known["my_name"].as_str(), lines: known["lines"] == true }.read(text, &|name| known.get(name).cloned())
    }

    #[test]
    fn nobody_is_somebody_and_a_sentence_starts_with_a_capital() {
        for (text, words) in [
            ("{name} folded you a note.", "Somebody folded you a note."),
            ("A bottle from {name} is here.", "A bottle from somebody is here."),
            ("Knock, knock. {name} is at the door.", "Knock, knock. Somebody is at the door."),
            ("{name} sent {amount} .", "Somebody sent."),
        ] {
            assert_eq!(read(json!({}), text, json!({})), words);
        }
        assert_eq!(read(json!({}), "{name} is here.", json!({ "name": "juno" })), "juno is here.", "a name is written as its owner writes it");
        let game = |most: u64| json!({ "who": "together", "people": [2, most] });
        assert_eq!(read(game(2), "{names} play snake.", json!({})), "You and a friend play snake.");
        assert_eq!(read(game(8), "Music plays, {names} wait for {others}.", json!({})), "Music plays, you and your friends wait for your friends.");
    }

    #[test]
    fn the_person_here_reads_their_own_name() {
        let known = |name: Value| json!({ "name": "me", "names": ["me", "Juno"], "points": { "me": 3, "Juno": 2 }, "my_name": name });
        for (text, words) in [("{name} is hungry", "Ada is hungry"), ("{names} are here", "Ada and Juno are here"), ("{points}", "Ada 3, Juno 2")] {
            assert_eq!(read(json!({}), text, known(json!("Ada"))), words);
        }
        assert_eq!(read(json!({}), "{points}", known(Value::Null)), "You 3, Juno 2", "nobody said what they are called");
        let mut board = known(json!("Ada"));
        board["lines"] = json!(true);
        assert_eq!(read(json!({}), "{points}", board), "Ada 3\nJuno 2");
    }

    #[test]
    fn a_picture_in_words_is_what_it_shows() {
        assert_eq!(read(json!({}), "{name} stuck this on you: {what}.", json!({ "name": "Juno", "what": "picture:soap-bubble" })), "Juno stuck this on you: a soap bubble.");
        assert_eq!(read(json!({}), "{what} at 7:30, {when}", json!({ "what": "picture:🍡", "when": "19:30" })), "🍡 at 7:30, 19:30");
    }
}
