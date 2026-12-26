# play-moments

**Anything fun that happens on a screen is one row of plain data, called a moment.** Coins rain when somebody buys
something. A friend's sticker walks along your windows. A whole mode dims the house lights for a premiere. What we ship,
what a person makes and what an AI writes are the same kind of row, so all of it can be opened, changed, saved and shared.

It is made for xDive, xstage and any web page, and knows none of them.

- **One core decides.** Written in Rust, built natively for a service and as WebAssembly for pages. The same row, seed and
  events give the same moment on every computer.
- **One player draws.** A see-through web page part: pictures with materials and light, 85 motions, effects, words with looks.
- **Each app only hosts.** It plays the sounds, moves its own cursors, passes clicks on and tells what happened.
- **Nothing runs when nothing plays.** No timer, no panel, no drawing.
- **One action stops everything**, at once, and no row can hold it up.

## What is in it

| | How many | Where |
|---|---|---|
| Ready-made moments, in 9 packs | 193 | `read-data/packs/` |
| Motions, effects, materials, forces, looks, styles, lights | 85, 34, 30, 22, 23, 18, 14 | `read-data/*.json` |
| Things that can set one off | 64 | `read-data/events.json` |
| Pictures of our own, and every emoji | 100 | `read-data/pieces/pictures.json`, `emoji.json` |
| Sounds, real recordings with several takes each | 158 | `read-data/pieces/sounds.json` |
| Songs and places that loop without a gap, all real recordings | 45 | `read-data/pieces/songs.json` |

A new picture, sound, motion, look or moment is one more row, and needs no code. Every piece carries who made it, where it
is from, its licence, and whether it may be shipped and passed on.

## See it

```sh
npx http-server . -p 8080      # in this folder, any file server does
open http://localhost:8080/show/gallery.html
```

The gallery shows every row and plays one when you press it. `show/gallery.html?row=cha-ching` opens one of them.

## Write one

[THE-FORMAT.md](THE-FORMAT.md) is all a person or an AI needs. Then check it:

```sh
node do-work/moments.mjs check my-moment.json     # what is wrong, in plain words, and what it needs a yes for
node test/film.mjs "show/gallery.html?row=my-moment" --ms 5000 --every 100 --sheet 12 --out /tmp/film
```

People make them without seeing a row: `MomentMaker` in `tools/screen-look` (Mac) says every moment as one sentence, and
every word in it can be pressed and changed.

## Use it

| In | How |
|---|---|
| A web page | `import { openStage } from './show/stage.mjs'` |
| A Mac app | The package `do-work/moment-stage-swift`: a see-through panel over the desktop, clicks, sound, stop |
| An app with a server | `do-work/on-a-server.mjs`: it decides and says what is heard, every open page draws the same |
| A service | The crate `do-work/rust`: which rows play and when, and what each of them needs a yes for |

[HOW-THE-PARTS-TALK.md](HOW-THE-PARTS-TALK.md) has every message between them.

## The rules every host gets for free

- A moment waits while the person is on a call, in a show, recording, playing or typing a password, unless its row says otherwise
  and they agreed.
- A friend's moment never plays without a yes for what it does. The check works that out from the row. The row can't claim it.
- Words from outside are cleaned: no links, numbers or blocked words, never longer than the limit.
- Nothing flashes more than twice a second, all moments together: `show/guard.mjs` looks at every frame before it is shown. With "reduce motion" on, many moving things become one that stands still.
- Every number has a limit, and `read-data/limits.json` says who set it and why.
- No row holds code.

## Check it

```sh
cargo test --release                       # in do-work/rust
node --test test/*.test.mjs                # after node do-work/build.mjs
swift test                                 # in do-work/moment-stage-swift
```

After changing rows: `node do-work/build.mjs data`. After changing the core: `node do-work/build.mjs`.
