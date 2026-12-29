# actor-rows-from-ai-sessions

Says which AIs are on this computer and what each is doing now. No network, nothing is ever written, and no AI has to
say anything: its own program already leaves the trace.

## What each AI is doing right now: `actor-discovery doing` (Rust, `do-work/rust/src/doing.rs`)

One row for every AI at work, and for one that ended a moment ago:

```
$ actor-discovery doing </dev/null
{"rows":[{"id":"…","source":"t3-code","session":"…","parent":null,"provider":"claudeAgent","title":"…","state":"working",
  "kind":"test","say":"Running tests","since_ms":1798077908876,"same":null,"windows":["T3 Code"]}],"failed":[]}
$ echo '{"about":"<id>"}' | actor-discovery doing    # exactly what one of them is doing, for its owner
$ echo '{"kind":"command","command":"cargo test"}' | actor-discovery say
Running tests
```

- `say` is always one of our own sentences, from `read-data/what-an-ai-is-doing.json`. Nothing from an AI's work is ever
  copied into it, so it can be shown to anyone. Only the `about` question gives a file's name or the AI's own sentence.
- `state` is `working`, `needs-you`, `finished` or `failed`. `parent` is the AI that started this one.
- `same` is equal for two AIs changing the same file. It is scrambled anew at every start, so it tells nobody which file.
- A program with a database is a row in `read-data/chat-stores.json` (`doing`, `kinds`); one that writes a log is a row
  in its `logs`. A new word, tool or program is one row, never code.
- As a library: `doing::answer(json)`, or `actor_discovery_doing_json` from C. About 3 ms an ask. Checked on 114,376 real
  steps of two days (Dec 23, 2026): 35 read as a plain "Working".

## What stands in one chat's own record: `record::record` (Rust, `do-work/rust/src/record.rs`)

Who said what, what the AI did, wrote and got to see, out of the record its program keeps anyway. For the chat's owner:
these are the words themselves, so the command says only how many lines there are and how long it took.

```rust
let first = record(&DoingRequest::default(), "<thread or session id>", 54_000, None)?;   // the newest lines, up to so many letters
let new = record(&DoingRequest::default(), "<the same id>", 54_000, Some(&first.mark))?;  // only what came since
```

- A line has `ms`, `whose` (`person`, `ai`, `did`, `wrote`, `saw` or `other`: another AI wrote it) and `text`. `cut`: something
  older was left out. `anew`: these lines begin the record, so they take the place of the ones before.
- `program` and `session` say where it was read. A T3 thread is read from the log of the program behind it; with no log
  there, from T3's own messages.
- Where the words are, whose they are and the limits stand in `read-data/chat-stores.json`, under `record`.
- A log is read from its end, never whole. On logs of 1.3 to 1.8 GB (Dec 28, 2026): 5 to 21 ms, 1 ms when nothing is
  new, and once in a new process 10 to 25 ms more to find the logs. `actor-discovery record <id> [letters]` measures it.

## Each thread's name, state and last words: `do-work/what-each-ai-thread-is-doing.mjs`

Reads the chat programs' own stores: one row for each thread, with its name, its state and its last words.

```js
import { createThreadReader } from './do-work/what-each-ai-thread-is-doing.mjs';

const reader = createThreadReader(); // stores (default read-data/chat-stores.json), within_hours 24, timeout_ms 4000
const { threads, failed } = await reader.read();
// threads: [{ key, id, store, program, title, provider, state, since, said }], newest first
// failed:  [{ store, error }], only for a store that is there and did not answer
await reader.close();
```

- `state` is `working`, `needs-you` (it asks the person something), `finished` or `failed` (until the person has opened
  the thread there), or `idle`. `since` is when that began, in ms. `said` is the thread's last whole message.
- A thread another thread started for itself is not listed, nor an archived one.
- A store is one row in `read-data/chat-stores.json`: the file and the question (SQL). Another chat program is one more
  row. One question takes about 6 ms, in a thread of its own, on a read-only connection that is closed again.
- It needs Node 22.13 or newer (`node:sqlite`).

## Which AI programs run: `do-work/rust` (`actor-discovery`)

A Rust library and command: the AI programs in the process list, and one chat program's transcript folders with their
helpers. `actor-discovery discover-agy` and `filter-procs` read a request as JSON on standard input and print JSON;
`read-data/activity-truth.json` says when a program counts as idle.

Tests: `node --test tools/actor-rows-from-ai-sessions/test/*.test.mjs` and `cargo test` in `do-work/rust`.
