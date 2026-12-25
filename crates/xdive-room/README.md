# xdive-room

The rules of a room: who is in, and who may see, say or ask for what, on which thing, until when.
A message goes in; what to tell whom comes out. No network, clock, files, threads or chance, so a Mac and a server decide alike.

**There is no list of kinds.** People, AIs, screens, tools, actions and answers are described in their own words. The room carries those words as they came and never reads them.

## How it works

- **Someone** has an id and their own words. A person and an AI are the same here; whose AI it is, is something they say, not proof.
- **A thing** has an id, an owner, the device it is on, and the owner's own words.
- **Three permissions**, per person and per thing: `see`, `say`, and `{"ask": "<action>"}`. The room itself counts as a thing the host owns. A thing's `open` lets everyone in the room see it or say something about it; asking always needs its owner's yes, to one ask, until a time, or until withdrawn.
- **Say or ask** is the sender's own claim (`"ask": true`). Lying gains nothing: what is said only ever arrives as `Said`, and a receiving end starts something only on `Do`, which the room sends after the owner's yes, to the one device the thing is on.
- **Private**: an ask or its answer can say `"private": true`. Then only the asker is told the answer; either side can choose it and neither can undo it.
- **Pieces**: an answer that says `"more": true` is one piece, and the ask goes on. The first answer without it ends the ask. So do a stop, a removal, and the thing or the room going away; a piece that comes later is refused. Each piece is checked again like the first, and once one was private, all later ones are. The room keeps no pieces, and an ask counts once however many it gets.
- **Typing into something running**: an ask with `"into": <number of the first ask>`. Only whoever made that ask can, only while it runs, and only on the same thing; anyone else hears that there is no such ask. The first yes covers it, so it arrives as `Into`, never as `Do`: hand it to what is running, and never start anything with it.
- **The room's own operations** are asks about the room itself: `invite`, `offer`, `watch`, `yes`, `withdraw`, `remove`, `end`. Coming in and leaving are calls (`join`, `leave`), because the connection proves them, not a message.
- Today's view, draw and control are rows in `read-data/starting-rows.json`, and so are the limits.

## The caller's part

- **Prove who it is.** Before `join`, check who the device belongs to. An invite only lets newcomers in; anyone may hold a link. Give each newcomer something of their own, such as a key, and take only that as proof when they come back. Then call `join` with no invite, which works even after their link was closed. Give everyone who comes by an open link a fresh id.
- **Never pass on a `from` that a message claims.** Limit how many devices may connect; the room does not.
- **Send every `tell`, then close every `close`.** When `new_key` is set, make a new room key.
- **Pass time as a counter in milliseconds**, and call `tick` at `wake_at`. Call `leave` only after giving up on a connection.
- **The room only chooses who is told.** If messages travel sealed with a key the whole room shares, seal a `private` answer for the asker alone.
- **When a thing names another device than before, or its own device loses the room, that device stops everything it was still doing with it**, such as a held button. The room cannot list those, because they expect no answer.
- **Save the room with serde.** The saved text holds what was said, so keep it as private as the room.

## Who came with whom, limits and forgetting

An invite's `with` names the person its guests come with. When that person is removed, so are they, down the chain, with one new key. Only the host may leave it empty or name someone else; a guest can name only themselves. Someone who left is forgotten after a day, unless they own, kept, were given or refused something, or brought someone still known.

Limits are rows, with how each was chosen, and count per person. Kept things that go over push out that person's oldest; an offer, yes or invite that goes over is refused. There is no limit on people, things or rooms.

One call, release build, on a busy M5 Max Mac, the middle of 50 tries, before anything is written as JSON or sent (`cargo test --release --test speed -- --ignored --nocapture`):

| People and things | One cursor message | One join | One yes |
|---|---|---|---|
| 10 | 0.002 ms | 0.01 ms | 0.003 ms |
| 100 | 0.03 ms | 0.15 ms | 0.02 ms |
| 1,000 | 0.4 ms | 3 ms | 0.13 ms |

## Something invented on the spot

Nobody planned for a smell machine. It works with no change here:

```rust
use serde_json::json;
use xdive_room::{Limits, Message, Opening, Room, Told, Words};

let limits: Limits = serde_json::from_str(r#"{"message_bytes":262144,"messages":1200,"operations":100,"take_backs":100,"per_ms":1000,
    "kept_per_thing":256,"kept_bytes":4194304,"things_bytes":4194304,"invite_bytes":262144,"watch_bytes":262144,"open_asks":64,"forget_after_ms":86400000}"#).unwrap();
let mut room = Room::open(Opening { id: "r".into(), host: "maya".into(), ends: None, limits }, 0);
let read = |text: &str| Message::read(text).unwrap();

room.join("mayas-mac", "maya", Words::default(), None, 0);
room.hear("mayas-mac", read(r#"{"id":"1","name":"invite","ask":true,
    "body":{"id":"link-1","who":"nose","with":"maya","see":true,"say":true,"until":null}}"#), 1);
room.hear("mayas-mac", read(r#"{"id":"2","name":"offer","ask":true,
    "body":{"id":"kitchen","words":{"gives":"smell","can":["puff"]},"open":{"see":true}}}"#), 2);

// An AI comes in, says what it is, and asks for something no one has heard of.
room.join("some-computer", "nose", json!({"ai": "of maya", "good_at": "bread"}).into(), Some("link-1"), 3);
let out = room.hear("some-computer", read(r#"{"id":"3","about":"kitchen","name":"puff","ask":true,
    "body":{"scent":"cardamom","seconds":2}}"#), 4);
let Told::Wants(ask) = &out.tell[1].what else { panic!() };

// Maya says yes to that one ask. Only now is her Mac told to do it.
let yes = format!(r#"{{"id":"4","name":"yes","ask":true,"body":{{"ask":{}}}}}"#, ask.number);
let out = room.hear("mayas-mac", read(&yes), 5);
assert!(out.tell.iter().any(|tell| tell.to == ["mayas-mac"] && matches!(&tell.what, Told::Do { message, .. } if message.name == "puff")));

let answer = format!(r#"{{"id":"5","about":"kitchen","name":"puffed","answers":{{"ask":{}}},"body":["warm",0.7]}}"#, ask.number);
let out = room.hear("mayas-mac", read(&answer), 6);
assert_eq!(out.tell[0].to, ["some-computer"]);
```

That example runs with the tests: `cargo test`.

## Today's room rules that are not here

Compared with `surface_room.mjs`, `signal_server.mjs` and their tests on Dec 24, 2026. What is not named here has a rule and a test in this library.

**Dropped, on purpose**

- The closed lists of kinds of screens and of input. Something nobody planned for is carried, never refused for its kind.
- At most 64 screens in a room. Each person's things have a total size instead.
- One screen active for the whole room, and layers hidden for everyone. Each person chooses what they look at.
- Pictures one by one, and who may send them. The picture is live video, outside this library.
- The host approving control of someone else's screen. Only the owner of a thing gives that yes. The host can still remove the thing or the person.

**Still needed, but the caller's part** (see above)

- Signed links: changed, run out, for another room, or in the wrong place in the address. The longest time a link or a room may last.
- Links for some screens only. The caller turns the thing's `open` off, and its owner gives `see` to each person.
- The same handed-over cursor arriving twice. Whoever receives it checks its id.
- Web addresses that are safe to share, relay passwords, the size of a web request, and who may open rooms on a server.
- 410 for a room that has ended and 404 for one that is not known.
