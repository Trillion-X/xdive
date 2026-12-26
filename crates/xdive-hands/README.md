# xdive-hands

The one door on the owner's computer. An ask goes in, pieces of an answer come out, then an end.
No network and no user interface. It builds on Mac, Windows and Linux. **Nobody has run it on Windows yet.**

**There is no list of kinds.** The door never reads what an ask is about. It knows who signed it, whether the owner said yes, and what the owner's rules answer. What can be done is whatever hands are registered behind it.

## How it works

- **A guest is a public key.** What they call themselves is never looked at.
- **A yes** says which guest, which actions, until when, and whether they may bring others, such as their AIs. Yeses live in memory only.
- **A page** gets a random name from the door, under one yes. The guest signs it with every ask, together with a number the page counts itself, the action and the exact text. So an ask runs once, and an old one is worth nothing after a restart, a stop or a new yes.
- **Bringing somebody** is signed too: the friend signs their page's name and the other's key. That lasts as long as the yes. After they take anybody back, only a page named later can bring somebody in. One the owner stopped stays out until a new yes, and nobody who was brought can bring others.
- **Every yes and every stop takes the next number** from one counter. A yes with a lower number than a stop that covers it is dead, with its pages and all work begun under it.
- **The rules are told what an ask will really touch**: the real path behind a link or an undo number, the folder a program starts in, the program that is typed into. The hand then uses exactly that, or refuses.
- **An answer** is pieces, then one end. `Out::more` tells which are not the last. `NoName` means the page needs a new name, `NoYes` that the owner has to be asked. A slow reader slows the program down.
- **Stop** ends a program and all it started. All of them are held still first, and what they read and write stays open until they are gone, so a stop is no reason for a program to do its next step. It is also looked at right before every start, between pieces of a file, and at the moment a file takes its place. `Door::stop` comes back in about a second, also when the system itself is slow to answer. What isn't gone by then, or can't be told yet, is named, and the door's own thread goes on until it is.
- **What it can do** is in `Door::can`: every action in words, with a JSON Schema and an example, and facts about this computer.

| Action | |
|---|---|
| `run`, `terminal` | A program, plain or in a live terminal |
| `type`, `resize` | Asks of their own, with the number of the first one. Only the page that started it reaches it, and this is the only way to get a word into a program |
| `read`, `write` | A file in pieces, with its SHA-256. For a `write` that is signed before the pieces come, and nothing lands that doesn't fit it |
| `change`, `list`, `undo` | One place in a file, a folder, and putting an old file back |

A write goes to a new file next to the old one, and the two then swap places in one step. It gets the old one's owner, permissions and notes. If somebody else saved in between, theirs wins. The old one is kept for undo, for the guest who replaced it and for the owner. When the limit is reached, whoever keeps the most loses their oldest, so nobody can push out what others keep.

New hands are one more `Hand`. The door does not change.

## The caller's part

- **Keep `Owner` away from everything but the owner's own side.** `Owner::yes` is for the owner's own hand. `Owner::ask` needs no yes and no signature, for things like the undo button.
- **Give `person_signed` as `Checks::proof`** for xDive's rooms. It is the same form as `person_key.mjs` and `RoomPersonKey.swift`. The purposes are `ask`, `brings` and `leaves`.
- **Ask `Door::name` for each page**, and say `Door::gone` when it closes. Keep the number of the yes for that. A name is no secret.
- **Sign each name with this computer's key**, together with the guest's key and a random word the page made up. A page signs nothing before it has checked that. Otherwise a server can swap two names, and an ask for one computer or page runs on another.
- **Answers aren't signed.** Whoever carries them can change them or make them up.
- **`Checks::rules` are the owner's wishes, not a wall.** A hand can want the owner asked too, for something like locking the computer, and then `Go` is not enough. Only a yes with `asks_nothing` passes over that. `No` always counts.
- **When an answer is `Asks`, ask the owner, call `Owner::yes_to`, and hand in the very same ask again.** Give `yes_to` the reason the owner was shown. It says no when another one waits by now, and then the owner is asked anew. So are they when the ask would touch something else, or comes more than a minute after their yes. The guest can send it again as well, and that is no yes.
- **Put `StopEveryone::now` on the stop key.** It waits for nothing, from any thread.
- **Take every answer to its end, or drop it.** Dropping it stops that ask. Call `ask` and `feed` on the guest's own line: a disk that hangs holds up the first, and a file that is behind the second.
- **Pieces are at most 65,536 bytes**, so as base64 they fit a room message.
- **Pass in the environment programs get**, also `HOME` and `SHELL`. A terminal adds only `TERM`. Keep keys and tokens out of it, and out of your own too: a program run as the owner can look at the owner's other programs.
- **Pass in xDive's own folder and app**, so file actions stay out. They have to exist.
- **Limit how much one guest may ask at the same time.** The door does not.

## What it can't do

- **Undo what a program did.** Undo is for `write` and `change`, and only while the old file fits the limit. The answer has no undo number otherwise.
- **Hold a guest who may run programs.** They can do what the owner can. Closed places stop accidents, not somebody with a terminal, and a second name (a hard link) made that way is not seen.
- **Notice an ask that came late.** Whoever carries the asks can hold one back and hand it in as long as the same page is open. They can also hold back a `leaves`, or repeat one, which only ever takes away.
- **Tell a friend's keys apart.** With one that the owner stopped gone, they can bring a new one under the same yes. Stopping the friend ends that.
- **Always end a program made to run away.** `Door::can` says which way is in use:

| | What holds a program | What gets away |
|---|---|---|
| Linux | A cgroup, where the user's systemd lets this service make one | One that asks systemd to start it, or moves itself out |
| Linux, otherwise | A process group, and looking for what shows it is ours | One that leaves its group and its parent, and clears its environment. One that became another user, such as with `sudo`. One that nobody may look into, such as `ssh-agent` |
| Mac | The same | The same. A Mac also hides the environment of Apple's own programs, so those get away more easily. One that asks the Mac itself to start it, such as with `open` or `launchctl` |
| Windows | A job object without permission to leave | One started through something else, such as Task Scheduler. In a terminal, one started in the moment before the program is in the job |

  Who got away and hides like that is not in the report either, and keeps up to three of the door's threads as long as it holds its output open. Whoever is seen once stays known, and is ended.
- **End a storm in one moment, outside a cgroup.** A guest's programs can start others faster than the door finds them. Each one found is held still, and they are ended when nobody new comes. Until then the stop names what it found, and "maybe more". Meanwhile a storm can take all the room this user has for programs, and most of the computer's time. The system can then take seconds to answer the door, inside a cgroup too, so a yes that runs out during one can end its programs that much late.
- **Be sure whose a program is, outside a cgroup.** Its mark is in the environment, and a guest can plant it where the owner's programs get it. It only counts for a program whose parent is gone, so an owner's program that lost its parent could be ended with a guest's.
- **Get much, or anything that isn't text, straight into a program.** Write a file first, and let the program read that.
- **Clean up after a crash.** If this service is killed, programs go on running on Mac and Linux, or stay frozen when it was in the middle of a stop. A half-written `.xdive-new-` file can stay next to its target.
- **Keep everything about a file.** A replaced file with several names (hard links) changes only under the one that was asked for. A new one never runs as its owner (setuid), also after an undo. On Windows, extra streams are lost by an undo that makes the file again, and a half-written file can be read by whoever may read its folder. Where the owner of a file can't be kept, nothing is changed and the answer says so.
- **Keep an old version as it was, when a program still has it open.** What is kept is the old file itself, so that program goes on writing into it. It counts with its new size, at the latest after some more writes.
- **Leave no trace right after a stop.** A half-written `.xdive-new-` file can still appear just after `Door::stop` came back. It goes away by itself and never lands.
- **Swap in one step on every disk.** Some can't. There, a save by the owner in the last instant can be lost.

## Measured

On December 24, 2026, on a very busy M5 Max Mac, and in Docker on the same Mac for Linux. Each time is the middle one and the worst, in milliseconds: of 100 stops on Linux, and of only 5 on the Mac (`cargo test --release --test numbers -- --ignored --nocapture --test-threads 1` does 100).

| A program that started a program that started a program | Mac | Linux, process group | Linux, cgroup |
|---|---|---|---|
| Last sign of life after a stop | 0.2, worst 0.2 | 0, worst 4 | 0.1, worst 6 |
| `Door::stop` came back | 16, worst 39 | 5, worst 13 | 8, worst 73 |
| All gone from the system's list | 21, worst 46 | 5, worst 14 | 8, worst 73 |
| Last sign of life after the stop key | 0.1, worst 0.1 | 0, worst 4 | 0, worst 4 |
| All gone from the system's list after the stop key | 17, worst 38 | 4, worst 17 | 8, worst 33 |
| One that left its group and its parent, gone from the list | not measured | 4, worst 11 | 8, worst 63 |

That measurement fails when any of them still does something 50 ms after the stop, or when a stop takes over 1.25 seconds. In a cgroup one stop in hundreds takes 200 ms or a little more on a computer that is this busy (219 at worst): it waits that long for all to stand still, and then goes on. In that run the last sign of life was 19 ms after the stop at worst.

**A program that is only just being started can go on for longer.** The system starts it a moment before it tells the door which one it is, and the door ends it as soon as it knows. On a Mac as busy as this one that moment was 428 ms at worst in 600 stops, and mostly under 1 ms. A measurement of its own fails when it takes over 1.25 seconds.

On a Mac a killed program does nothing more, but can stand in the system's list for some milliseconds after `Door::stop` came back.

| A file of 2 GB | Mac | Linux |
|---|---|---|
| In, in pieces | 5.7 s | 7.7 to 8.1 s |
| Out, with the same SHA-256 | 3.5 s | 3.2 to 5.0 s |
| One place in it changed, and put back | 4.3 s | 5.1 to 6.1 s |
| Out through a program | 2.6 s | 2.2 to 3.9 s |
| The most memory in all of that | 7.3 MB | 5.4 MB |

## Something nobody planned for

```rust
use serde_json::{json, Value};
use std::sync::Arc;
use xdive_hands::*;

struct Smell;

impl Hand for Smell {
    fn can(&self) -> Vec<Can> {
        serde_json::from_str(r#"[{"name": "puff", "does": "Makes a smell.", "takes": {"type": "object"},
            "gives": "How warm it got.", "example": {"scent": "cardamom"}}]"#).unwrap()
    }

    fn act(&self, ask: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        work.step(|| Ok(json!({"smells_of": ask.body["scent"], "warm": 0.7})))
    }
}

// Real callers give `person_signed` here.
let checks = Checks { proof: Box::new(|_, _, _, _| true), rules: Box::new(|_, _| Rule::Go) };
let (door, owner) = Door::open(checks, vec![Arc::new(Smell)]).unwrap();
let puff = |name: &str, number| door.ask(Signed {
    guest: "key-of-nose".into(), name: name.into(), number,
    action: "puff".into(), body: r#"{"scent": "cardamom"}"#.into(), signature: String::new(),
}).last();

assert_eq!(puff("made-up", 1), Some(Out::NoName));
let yes = owner.yes(Yes { guest: "key-of-nose".into(), may: May::Anything, and_theirs: false, asks_nothing: false, until: Until::Stopped });
let page = door.name(yes, "key-of-nose").unwrap();
assert_eq!(puff(&page, 1), Some(Out::Done(json!({"smells_of": "cardamom", "warm": 0.7}))));
door.stop("key-of-nose");
assert_eq!(puff(&page, 2), Some(Out::NoName));
```

That example runs with the tests: `cargo test`. `python3 tests/breaks.py` takes one protection out at a time, in a copy, and checks that a test notices.
