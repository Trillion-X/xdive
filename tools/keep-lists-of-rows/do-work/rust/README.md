# keep-lists-of-rows, in Rust

A person's lists on one computer: the AIs in a room, favourite moments, packs, friends. Rows in an order and inside each
other, with names, colours, icons, pins and folding, undo, and SQLite on the disk. The only dependency is `serde_json`.

- A list is kept as a Trillion list record and a row as its `values`, with the same fractional `order` key, so
  `as_trillion(list)` is what `POST /lists` and `POST /lists/<list>/rows` of `lists.mjs` take.
- `change(verb, args, ask)` is one step: `add`, `also`, `move`, `name`, `colour`, `icon`, `fold`, `pin`, `close`, `group`,
  `ungroup`, `remove`. `undo` takes a step back; the last 50 are kept. A call that changes nothing writes nothing.
- A group can say what it is for (`says`), what you see when you open its door (`place`) and which picture shows that
  (`picture`). Each is a verb like `name`, and `add` and `group` take them too.
- `close` with `closed` true or false says whether a group takes those who come by themselves. The caller of `arrive` looks at it.
- `arrive(key, group, ask)` lets somebody in who came by itself and has no place yet. It is nobody's step.
- `also` puts keyed `rows` in another group (`into`). A key still names its own row. Use the extra row’s id to move or remove just that place.
- The caller says who is there (`present`) and what a key goes by now (`same`, and `rekey`).
- A file from a newer version or a damaged one is left as it is, and the lists are kept beside it (`problem`).

xDive holds a copy of this folder at `tools/keep-lists-of-rows/do-work/rust`; its service's `lists_*` operations are the
door to it (`crates/xdive-service/src/lists.rs`).

Test: `cargo test`. `LISTS_AS_TRILLION=<file> cargo test trillion` also writes a list to read with `lists.mjs`.
