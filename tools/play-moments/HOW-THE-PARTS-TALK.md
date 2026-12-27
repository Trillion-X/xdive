# How the parts talk

One core decides, one player draws, and each app only hosts. That is all there is.

```
events ──► shelf (which rows, may it, whose turn) ──► stage (steps, boxes, forces) ──► commands + frame ──► player (draws) ──► host (sound, cursor, clicks)
            └────────── the core: Rust ──────────────────────┘                          └── web page ──┘     └ xDive, xstage, a browser ┘
```

- **The core** (`do-work/rust`) has no clock, no files, no network and no screen inside. Time comes in as milliseconds. The same inputs give the same answers on every computer. It is built natively for xDive's service and as WebAssembly for every page.
- **The player** (`show/`) is a web page part. xDive shows it in a see-through panel, xstage in its overlay page, a friend in a browser. There is no second player.
- **The host** plays sound, moves the app's own cursors, passes clicks and tells the time. It never decides what happens.

## The folder

| Path | What is in it |
|---|---|
| `THE-FORMAT.md` | The row. An AI that has read it can write one |
| `do-work/rust/src/` | `fit.rs` (does an `if` fit), `times.rs` (times, days and dates as people write them), `fill.rs` (names in curly brackets, cleaning), `check.rs`, `run.rs` (one stage), `forces.rs`, `shelf.rs`, `keeper.rs` (what one person has), `needs.rs`, `call.rs` (text in, text out) |
| `do-work/moments.mjs` | The core for a page or for Node |
| `do-work/on-a-server.mjs` | The moments of an app that has a server: it decides, and every open page draws the same |
| `do-work/takes.mjs` | Which recording of a sound plays |
| `do-work/build.mjs` | Makes `built-stored-bytes/` |
| `do-work/moment-stage-swift/` | The Mac stage: panels, clicks, sound, stop |
| `show/stage.mjs` | The player |
| `show/far.mjs` | One moment on several computers: both ends of it |
| `show/paint/` | Pictures with materials and styles, on the graphics card |
| `show/effects/` | Named effects: crack, water, frost |
| `show/looks/` | How words look: banner, newspaper, scoreboard, wheel |
| `read-data/` | Every number and word, as rows |
| `read-data/packs/` | Ready-made moments |
| `pieces/` | Picture and sound files |
| `test/` | Tests, and `film.mjs`, which films a page frame by frame |

## Units

Points from the top left of the stage, y down. `turn` in degrees, clockwise. Time in milliseconds. `loud` from 0 to 1. `at` is always a middle.

## Talking to the core

Text in, text out: `call({"do": …}) → {"ok":true, …}` or `{"ok":false,"words":"why, in plain words"}`. `moments.mjs` gives it plain functions.

| `do` | With | Gives |
|---|---|---|
| `data` | `data`: the rows of `read-data` | nothing. Once, first |
| `check` | `row` | `row` (defaults filled in, numbers inside the limits), `problems` `[{at, words}]`, `needs` (see below), `lasts` (ms, or null when it stays), `waits`: events it listens for that nothing sends yet and pieces nobody gives yet (`live:camera`), `told`: those that come only when somebody tells them |
| `open` | `wide`, `tall`, `seed`, `calm`, `me` | `stage` |
| `start` | `stage`, `row`, `event`, `blanks`, `people`, `facts`, `boxes` (numbers from yesterday), `inside` (the person's own version of a moment that plays inside it, by id), `seed` (the same one brings the same chances on every screen), `test`, `by` | `run`, `lasts` |
| `hear` | `stage`, `event` | |
| `would` | `stage`, `event` | `would`: what it would count, `{}` when it does something else, null when nobody listens. Nothing happens. A film asks it before its hand presses something |
| `fill` | `stage`, `run`, `blanks` | |
| `stop` | `stage`, `run` (left out: everything) | |
| `end` | `stage`, `run`: it is switched off, so what stays leaves and `goodbye` plays | |
| `keep` | `stage` | `kept`: one entry for each moment with `how.keep`, with its `run` |
| `back` | `stage`, `kept`: those entries, after a restart | `runs` `[{run, row}]` |
| `pointer` | `stage`, `who`, `at`, `down`, `keys` | |
| `ground` | `stage`, `boxes` `[[x,y,wide,tall]]`: the windows things can stand on | |
| `front_window` | `stage`, `box` `[left, top, wide, tall]` | |
| `size`, `calm` | `stage`, … | |
| `step` | `stage`, `ms` | `out`: the commands since the last step. The frame is fresh |
| `shelf_…` | below | |

Every answer about a stage may carry `out`, and says `next`: ms until something is due, 0 while something moves, null when nothing will happen by itself.

`close` and `shelf_close` give a number's memory back.

**An event** is flat: `{"on":"sale","id":"evt_9","name":"Juno","amount":25,"shown":"$25","test":true}`. Everything but `on`, `id` and `test` is a fact. `it`, `other` and `icon` may be a box `[left, top, wide, tall]` or a point `[x, y]`, when the thing it is about belongs to the app.

### Commands: what the player is told

`c` says which. The player does them in order.

| `c` | With | Do |
|---|---|---|
| `show` | `piece` (its number), `run`, `thing`, `kind`, `name`, `words`, `at`, `size` `[wide, tall]` (tall is null for words), `front`, `move`, `with`, `moves`, `taps`, `keys`, `who`, `for`, `seed`, `ground` (only `windows`), `box` (effects), `back` | Make it appear. `moves`: its place comes from the frame. `taps`: it takes clicks. `keys`: it listens to them. `back`: it was there before a restart, so no arrival |
| `move` | `piece`, `move`, `ms` | Do this motion now, then go back to rest |
| `change` | `piece`, `ms`, and only what is new: `with`, `size`, `at`, `words`, `name`, `kind`, `moves`, `into` (another picture at the next pose), `goes` (it is on its way for `ms`, the frame says where) | Change it, smoothly |
| `leave` | `piece`, `leave` | Do this motion, then it is gone. null: gone at once, it is past the edge already |
| `clear` | `run` | Gone at once, no motion |
| `sound` | `piece`, `run`, `kind` (`sound`, `song`, `video`), `name`, `loud`, `loop`, `speed`, `cut` (only a part), `of` (a video's: the piece of its picture) | Play it |
| `hush` | `piece` | Stop it within 30 ms |
| `say` | `words`, `voice`, `loud` | Speak |
| `tap` | `name` | A trackpad tap |
| `pick` | `piece`, `run`, `look` (`wheel`, `reels`), `names`, `won`, `ms`, `at`, `size` | Show the choice. The core goes on after `ms` |
| `set`, `unset` | `name`, `value` | A setting changed |
| `app` | `thing` (`cursor`, `view`, `icon`, `stickers`), `who`, `move`, `with`, `for`, `gone`, `back` | The app does this with its own thing. `back`: the moment is over, everything as it was |
| `tell` | `word`, `facts` (one object), `run`, `row`, `test` | Tell everybody. `touch` is told when things of two moments meet, at most once a second |
| `wants` | `pointers` (whose, beside my own), `front_window` | What only the host can see. Said when it changes |
| `count` | `run`, `row`, `boxes`, `more`, `who`, `keep`, `test` | A box changed, by so much `more`. `keep`: store it |
| `words` | `run`, `row`, `words` | The sentence, now |
| `ended` | `run`, `row`, `why`: `done`, `ended`, `stopped` | It is over |

### The frame: where moving things are

`Float32Array`, eight numbers for each piece with `moves`: `piece, x, y, turn, speed across, speed down, awake (1 or 0), standing (1 or 0)`.

A piece that has just come to rest is in it once more, with `awake` 0, so its last place is right. After that it is not in it. When nothing moves, the frame is empty and the player may stop drawing.

### The forces, inside the core

`run.rs` uses `forces.rs` only through this, so they can be made apart:

```rust
pub struct World;
impl World {
    pub fn new(wide: f32, tall: f32, seed: u64, rows: &serde_json::Value) -> World; // rows: forces.json
    pub fn add(&mut self, piece: Body);
    pub fn change(&mut self, piece: u32, change: Change);
    pub fn remove(&mut self, piece: u32);
    pub fn pointer(&mut self, who: &str, at: [f32; 2], keys: &[String]);
    pub fn ground(&mut self, boxes: &[[f32; 4]]);
    pub fn size(&mut self, wide: f32, tall: f32);
    pub fn step(&mut self);                                   // one 120th of a second
    pub fn happened(&mut self) -> Vec<Happened>;              // since the last call
    pub fn pose(&self, piece: u32) -> Option<Pose>;
    pub fn under(&self, at: [f32; 2]) -> Option<u32>;         // the front piece at a point
    pub fn moving(&self) -> bool;
}
pub struct Body { pub piece: u32, pub thing: String, pub force: String, pub at: [f32; 2], pub size: [f32; 2], pub shape: Shape,
    pub speed: f32, pub place: [f32; 4], pub ground: Ground, pub leader: Option<u32>, pub goal: Option<Goal>, pub who: String, pub front: u32, pub weight: f32, pub bounce: f32 }
pub struct Change { pub force: Option<String>, pub at: Option<[f32; 2]>, pub size: Option<[f32; 2]>, pub speed: Option<f32> }
pub enum Shape { Round, Box }                                  // from the piece's row
pub enum Ground { Edge, Windows, None }                        // from the place's row
pub enum Goal { Pointer(String), Piece(u32), Point([f32; 2]) } // for follow, magnet, flee, orbit, path
pub enum Happened { Touch(u32, u32), Lands(u32), Leaves(u32, Edge), Arrives(u32) }
pub struct Pose { pub at: [f32; 2], pub turn: f32, pub speed: [f32; 2], pub awake: bool, pub standing: bool }
```

### The shelf: which rows play, and when

One for each computer. In xDive it lives in the service, in xstage on its server. `now` is a count of milliseconds that only goes forward, never the time of day.

| `do` | With | Gives |
|---|---|---|
| `shelf_open` | `kept` (what `shelf_keep` gave last time) | `shelf` |
| `shelf_put` | `shelf`, `row`, `on` | `problems` |
| `shelf_drop` | `shelf`, `id` | |
| `shelf_hear` | `shelf`, `event`, `now`, `state` | `answers` |
| `shelf_due` | `shelf`, `now`, `state` | `answers` that waited, and `next`: when to ask again, or null |
| `shelf_done` | `shelf`, `id`: a moment from the line is over | `answers` |
| `shelf_may` | `shelf`, `row`, `from` (a friend's lasting key), `allowed` (action words they have a yes for), `now`, `state` | one answer |
| `shelf_keep` | `shelf` | `kept` |

Every event gets `hour`, `day` and `date`, as an `if` may ask for them. Those that were gathered are answered together: when fewer came than every way in asks for, the answer is `no`, “too few came together”.

An answer: `{"answer":"play","row":"cha-ching","event":{…}}`, `{"answer":"words","row":…,"words":"…"}`, `{"answer":"later","row":…,"words":"why"}`, `{"answer":"no","row":…,"words":"why"}`, `{"answer":"smaller","row":{…},"words":"why"}`.

`state`: `{"busy":["call","show","recording","game","typing","password","asleep"],"calm":false,"low_power":false,"child":false}`. A word nobody knows counts as busy.

### The keeper: what one person has

Their own moments, what is on, filled-in blanks, kept numbers, what plays now, and the verbs to find, read, make, change, play, stop and forget one. The same in xDive's service (`Keeper` with a `Store`) and on xstage's server. It has a shelf inside. A pack with `home: true` came with this app: its moments are on until the person says otherwise, and stand first. The ids in a pack's `loved` come with a heart.

Every call takes `keeper`, `now` (milliseconds since 1970) and `ahead` (how many minutes the clock on their wall is ahead of UTC). Every answer has `out` (the messages below, in their order), `next` (ms until something is due) and `changed` (there is something to write).

| `do` | With | Gives |
|---|---|---|
| `keeper_open` | `kept` (what `keeper_keep` gave last time) | `keeper`, `troubles`, `pieces`: their own pictures, sounds and videos as tables, for everybody else who has a core (`data`) |
| `keeper_ask` | `op`, `ask` (what the verb takes), `ai`: `{key, name}` of the AI that asks | `answer` |
| `keeper_hear` | `event`, `own`: the person did it here, with their own hand, key or voice. Then its `name` is `me`, unless it says another | `answers`, as from the shelf |
| `keeper_due` | | nothing: it is time |
| `keeper_left` | | nothing: nobody is there any more who draws |
| `keeper_keep` | | `kept`, to be written |
| `keeper_write` | `op`, `ask` with the person's `words`, `format` (the text of THE-FORMAT.md), `making` (a name for this one) | `ask`: what to ask an AI, or `answer` |
| `keeper_wrote` | `making`, `answer` (what the AI said), `by` | `ask` again, or `made` |

| Verb | With | Gives |
|---|---|---|
| `moments_find` | `words`, `pack`, `on`, `loved` (in the order they got their heart), `waits`, `most`, `whole` (false: without the rows). Or `choices`, a kind: what a word of the sentence can become, with `at`, where it stands: in `ends` and `while` an event may also be one that happens inside the moment | `groups` of `items`, `running`. `comes`: what it waits for, in words. `by_hand`: it plays when the person does something, the others wait for something to happen. `words`: its sentence as people read it, without curly brackets |
| `moments_read` | `id` or `row`, `lang` | the row, `words` as in the list, its `sentence` (`head`: icon, name, group and colour), `on`, `comes` (what it waits for, in words; null when only a click starts it), `blanks`, `boxes`, `group`, `needs`, `forget` (what `moments_forget` would do: `gone`, `as-it-came`, or null), `asks` (the word it has to know before it can come) |
| `moments_make` | `row`, `making` | the same. It is kept, and on when it is the person's |
| `moments_change` | `id`, and any of `row`, `put` `{at, value}`, `add` `{after, step}`, `drop`, `blanks`, `on`, `loved`, `undo` | the same. Another `colour` is also put where the moment was drawn in its old one. When the person fills in the blank that says when it comes, such as an alarm or a birthday, it is on |
| `moments_change` | a `row` with `keep: false`, and `put`, `add`, `drop` or `blanks`: while somebody still tries things | the same. Nothing is kept |
| `moments_play` | `id` or `row`, `event`, `blanks`, `test`. The person's press on one that waits for something is a test by itself: made-up facts, and nothing counts | `answer`, `run_key`, `words` |
| `moments_stop` | `id`, `run_key` or neither: everything | `stopped` |
| `moments_tell` | `event`: something this computer can't see by itself, such as `{"on":"sale","amount":25,"id":"order-17"}`. Only a word that is `told` in `events.json`, or one nobody has | `plays`, what each row does, and `words`, also about rows that wait for it and are off |
| `moments_forget` | `id`, `undo`. `picture:my-dog` for one of their own pieces | out of sight, or as it came |

The `sentence` has `parts`, and for a long row `lines`, one for each thing it does, with `parts` of their own. A part is `{words}`. One that can change also has `at` (what `put` takes), `kind` and `value`; with `may_go`, `null` takes them out. Numbers bring `least` and `most`. Words that come from a short list bring it: `choices`, and beside each its name for people in `names`. A place also has `boxes`, `[left, top, wide, tall]` from 0 to 1, null where it is no fixed spot. For every other `kind`, ask `moments_find` for its `choices`.

Only the app says `moment:ready` (it can draw now, and gets what stays), `moment:state`, `moment:told`, `moment:count`, `moment:ended`, `moment:keep` and `moment:piece` `{kind, name, file, ms}`: a picture, sound or video of their own. The app has the file, and gets the `value` for rows and the `row` for its other cores. And these two:

- `moment:typed` `{words}`: what the person typed where they talk to their AIs. When a moment waits for exactly that it plays, and `taken` is true: then no AI is asked. One that takes any words never swallows a question.
- `moment:people` `{people, may_send}`: who is in the room besides the person. `[]` is a room with nobody else in it, `null` is no room. Going in and out are `room.joined` and `room.left`.

What `events.json` says about each event, besides its words and facts:

| Field | What it means |
|---|---|
| `inside` | it only happens to a moment that plays, so it starts none (`starts`: it can, too) |
| `waits` | nobody sends it here yet, so it is not offered. An app says which of the events it sends |
| `told` | this computer can't see it, so it comes through `moments_tell` |
| `player` | the player hears it by itself while anything plays, so the app only sends it for rows that wait |
| `hand` | the person did it, with a hand, a key or their voice |
| `grows` | the fact that grows while it goes on, such as minutes. An `if` that fitted already has had its turn |
| `usual`, `asks` | what an `if` gets when it says nothing about it, and what it can't do without |
| `try` | the facts of a test |

Messages: `moment:play` `{run_key, row, event, blanks, boxes, inside, kept, test, most_ms}` (`most_ms`: how long the yes to somebody else’s moment lasts, for the `start` of the stage, which ends it then), `moment:hear` `{event, run_keys}`, `moment:fill`, `moment:words`, `moment:end`, `moment:stop`, `moments:changed` `{id}`, `moments:trouble` `{words}`. A `run_key` is the player's `key`.

**An app with a server** needs only this. The server has a stage that nobody sees. It decides, counts and says what is heard; the pages get the same words with the same `seed`, and only draw.

```js
import { openMoments } from './do-work/on-a-server.mjs';
const moments = openMoments({ core, kept, write, show, host, ai, format });
moments.hear({ on: 'sale', name: 'Juno', amount: 25 });  moments.ask('moments_find', { words: 'coins' });
moments.showing();  moments.quiet(true);  moments.close();
```

### What a row needs

`needs` is worked out from the steps, nested ones and every option of a `pick` included. It is a list of words of `actions.json`, each of which the person must have said yes to. The row can't say it.

## The player

```js
import { openStage } from './stage.mjs';
const stage = await openStage({ root, core, data, pieces, host, clock });
stage.start(row, { key, event, blanks, people, test, facts, by, boxes, own, kept });   // → run
stage.hear(event);  stage.fill(run, blanks);  stage.stop(run);  stage.end(run);  stage.keep();  stage.calm(true);
stage.pointer({x, y, down});  stage.key(name);  stage.ground(boxes);      // what `wants` asked for, and presses
await stage.step(ms);                                // only when clock is 'hand', to film it
```

`clock`: `screen` (its own frames, only while something is alive) or `hand`.

**A moment has a key.** Whoever starts a moment may give it a name of its own, `key` (xDive's service calls it `run_key`). From then on:
- everything the player tells its host about that moment carries `key` beside `run`: `sound`, `hush`, `say`, `app`, `set`, `unset`, `tell`, `count`, `words`, `ended`, `lasts`.
- wherever a run is asked for (`fill`, `stop`, `end`), its key does too.
- started again under the same key, it goes to the same stage, and `how.again` says what happens. So one key may have several runs. `ended` says how many of them go on: `left`. At 0 the moment is over.
- `kept` in `start`: the entry `keep()` once gave for it. It is there again as it was, with no arrival. `keep()` gives `[{key, kept}]`.

The core knows only runs. The player holds the keys.

`host`, all of it optional:

| | Called with | For |
|---|---|---|
| `sound`, `hush`, `say`, `tap` | the command. `sound` also carries the chosen take: `file`, `starts_ms` and `ms` (one round of a loop) | Sound always goes to the host, so the app's own mute key and levels hold, and no host has to know the pieces. In a plain browser `show/sound-in-a-page.mjs` does it |
| `app` | the command | The app's own cursors, view, icons and stickers |
| `set`, `unset` | the command | The app's look, how loud, surprises |
| `tell`, `count`, `words`, `ended` | the command | |
| `taps` | `[{piece, box}]` | What takes clicks right now. Everywhere else clicks go to what is behind |
| `wants` | `{pointer, ground, keys}`, each true or false, whenever it changes. All false at the start | A panel that lets clicks through sees no pointer and no keys, and a message to an app has no answer. So the player says what it needs, and the app pushes it until it is wanted no more |
| `rest` | nothing | Nothing is left. The host takes the panel away |

A page that shows the player (`show/moments.html`) is the host's other side. It has one door, `window.moments`:

| `window.moments` | With | For |
|---|---|---|
| `play` | a row, `{key, event, blanks, people, test, facts, by, boxes, own, kept, pieces, scale}` | starts it, gives the run; fails with the core’s words. `pieces` are files the app hands over: `{"picture:my-dog": address}`. Send `own: true` when the person set it off with their own hand, key or voice: a game they set off keeps moving in calm |
| `hear`, `fill`, `stop`, `end`, `keep`, `calm` | as on the stage above | |
| `game` | a row, `{id, me, from, people, key, pieces}`, on every computer the same | one game with friends, on a stage of its own over the others (“Two computers, one moment”). `from` started it |
| `heard` | `(message, from)` | a message of a game that came over the road, and the name that belongs to the connection it came on |
| `left` | `(id, name)` | that connection was closed |
| `data` | tables of rows, as the core's `data` | what this page doesn't know: an app's own events, a person's own pictures and sounds |
| `loud` | 0 to 1 | the sound the page plays itself |
| `pointer` | `[x, y]`, or `{x, y, down}`; for somebody else `(who, [x, y])` | pushed while `wants.pointer`, and for each name in `wants.pointers` |
| `front_window` | `[left, top, wide, tall]` | pushed while `wants.front_window` |
| `care` | `{low_power, hot, asleep}` | the computer saves power, is hot, or its screen sleeps |
| `ground` | `[[x,y,wide,tall]]`, front ones first | pushed while `wants.ground` |
| `key` | name, true when it goes down | pushed while `wants.keys`. Any browser name: the player calls them `left`, `right`, `up`, `down`, `space`, `a` |

What it says back is one object each time, `{"c": …}`: the commands of the host table (`sound`, `hush`, `say`, `tap`, `app`, `set`, `unset`, `tell`, `count`, `words`, `ended`), `{"c":"taps","boxes":[{piece,box}]}`, `{"c":"wants","pointer":…,"ground":…,"keys":…}` (with `pointers` and `front_window` when needed), `{"c":"lasts","run":…,"ms":…}`, `{"c":"send","message":…,"lane":"cursor"|"control","to":…}` (a game speaks to the others: to one name, or without `to` to all of them), `{"c":"rest"}`, and `{"c":"ready","askers":[…]}` once it can be called. In a plain browser there is no app to say it to: the page plays the sounds itself and answers its own `wants` with its own mouse and keys.

**`me` is the person at this computer, in every part.** Only a host can say that it was them (`own`, or a press in its own maker). Somebody else who is called that becomes "Me". An app hands in `my_name` with its facts, and people read that name instead.

**No moment is seen over a question that matters.** `askers.json` lists the programs whose windows ask for a permission, a password or a payment. The page gives the list with `ready`. While one of them has a window, the host cuts its place out of what is drawn, lets every press there through and gives it to nobody as an edge to stand on.

**A throw is a throw however it was made.** The player measures it over the last 120 ms by the real clock, whichever way the pointer's places came (its own events, or `pointer` from an app, or both). Dragged further than 24 points and let go slowly is a slow throw; less is a tap.

**Nothing flashes.** Every frame the player draws passes `show/guard.mjs` first, so no row, piece or host call gets round it: at most two flashes in any second, all moments together, and no blinking red: it may come and go once (`limits.json` `flashes`, `red-flashes`). Measured as WCAG 2.3.1 does: a change of brightness of a tenth or more, or to and from saturated red, over a quarter of any ten degrees of sight. That is about a ninth of the screen, so a quarter of any third-by-third of it is enough to count. These are the standard’s own numbers; the one margin is two flashes where it allows three. What would be one too many keeps the look it had until it may change; small things, sounds and taps go on. `stop` is obeyed at once.

What the guard sees: effects are read from their pixels. Painted things are pictured from their place, size, fading, how light and how red their picture is; cards and words by place, fading and when their words or colour change (a look row says `red: true` when its body is red). Our own motion is left out, so a single squash or drop is never held. It is put in when a row asks for it again within a second (`move` on a thing that is there) or when three or more large things came within one second. A video that flashes is dimmed. `stage.held` counts the frames that were held.

**Nothing waits for a piece for ever.** A picture that is missing, broken or more than 8 s on its way is shown by its name. Only the player knows when a video is over: it says `hear` `{on: 'finished', piece, run, thing}` once, at the end of the video's own length, for a video without a number `for`. A video that never comes shows its name for 4 s and is then over. `rest` comes even while something is still on its way.

**Words that come from a row are set as text, never as markup.** The player fetches nothing by itself: `pieces(kind, name)` gives a picture's bytes or address, and the host decides from where.

## A video is heard

1. A video's row names the file with its sound (`takes`), written beside it when it came in. The core asks for both in one step: `show`, and `sound` with `of`, with one `cut`, `speed` and `loud`.
2. The player holds the sound back until the picture can draw the first frame of its part, and the moment's clock waits with it, at most 2 seconds.
3. Then both start in one go. A host that knows how long its sound is on the way says so (`sounded`), and the picture counts from then.
4. The sound leads. The app plays it like every sound, so level, mute and stop hold; a part goes round without a gap inside the sound player.
5. The picture follows the clock the sound started on: more than 120 ms off it is put there, under that it plays up to 8 % faster or slower.
6. Both clocks are the computer's own, so over ten seconds they drift by well under a millisecond.
7. What ends the picture ends the sound: the core says `hush` with every `leave`, and a stop clears both in the same frame.
8. A speed, loudness or part changed while it plays stops the sound, because it would be out of step.
9. No sound file, no `loud`, or `speed` 0: the picture plays silently and waits for nothing.
10. In a film nothing waits: each picture is put where the sound is at that instant, and the sound is laid from the same `cut`.

## Two computers, one moment

**One computer runs the moment, the others draw what it says.** Whoever starts it has the only true stage. Every hand goes in there, and what comes out goes to everybody. A game knows nothing of it. `show/far.mjs` has both ends, and to the player each is a core: an object with `call` and `frame`.

```js
import { openFar, openShared } from './far.mjs';
// whoever starts it
const end = openShared({ core, say, people, me, id });
// each friend, after their yes
const end = openFar({ core, say, people, me, from, id, clock: () => performance.now(), pieces });
const stage = await openStage({ root, core: end, data, pieces, host, me });   // a stage of its own, over the page's own one
stage.start(row, { key });                                                    // the same row on both
end.hear(message, from);                                                      // what came over the road
```

- `say(message, lane, to)`: `lane` is `cursor` (fast, may lose some) or `control` (in order, loses nothing). `to` is a name, or nothing for everybody.
- `from` in `hear` is the name that belongs to the checked connection, never one out of the message.
- `people`: the same names in the same order everywhere, each only once. The first has the left edge.
- `id`: a word for this one game, the same everywhere. `pieces`: what came with the invitation, `["picture:my-dog"]`.
- `end.left(name)` on the starter's side: that connection was closed. `end.over`: the game is over.

It begins when everybody it needs is there, for all in the same moment. Until then, and after 2 seconds of silence, it says for whom it waits and stands still. After 20 it ends. Escape on a friend's computer takes only that friend out.

Every message is `{"type":"moment","say":"game","id":…,"k":…}`, 15,000 bytes at most:

| `k` | From | Lane | With |
|---|---|---|---|
| `at` | starter | `cursor` | `t` its time, `p` six whole numbers for each thing that moved: number (counted from the one before), across, down (ten-thousandths of the screen), turn, speed across, speed down (thousandths a second). `h` for each of `people` the last `hand` that is in it. `w` for whom everybody waits. At most 30 a second, and one every 400 ms when nothing moves |
| `do` | starter | `control` | `n` counts up, `t`, and `out`: commands, places as shares. A `show` says only what differs from the one before. Or `rests` `[[t, piece, across, down, turn]]`: these have come to rest. Or `left`: who is out |
| `now` | starter | `control` | everything as it stands, in `part` `of` parts. `n`: what comes next is `n + 1` |
| `over` | starter | `control` | it is over, for who missed it |
| `hand` | friend | `cursor` | `n`, `x`, `y` from 0 to 1, `s` the time of the picture they saw, `keys` that are held |
| `hand` | friend | `control` | the same with `on`: `tap`, `hold`, `let-go`, `flick`, `close`, `shake` or `key`, and `did`, which counts them |
| `again` | friend | `control` | how do things stand? |
| `bye` | friend | `control` | Escape |

**What a friend's page believes.** Commands go through a closed list, each field through `limits.json`, words through the core's cleaning, pieces only by names that ship or came along. `set`, `tell` and `count` do nothing there. Of the app only a `cursor` moves, and only if the row does that. The starter finds out by itself what a friend's hand pressed, in the picture that friend saw. Letters leave a computer only while a row listens for `typed`.

**What makes it feel near.** What stood where my pointer was stands where my pointer is now, on each side by itself, so a paddle keeps its edge. What I press gives way at once. Everything else is drawn 50 to 120 ms behind the newest picture, as little as the line allows.

The numbers and the words are in `read-data/together.json`. `test/line.mjs` is a made-up line, `test/together.html` shows two screens side by side, `test/pages.html` the real page twice.

## Rows in `read-data`

Every file is `{"what": "one sentence", "rows": {id: {…}}}`. Every row has `words`, one line a person can read.

| File | A row holds |
|---|---|
| `events.json` | `facts` `{name: {kind, outside, adds}}`, `try` (values for a test press), `hand`: the person does it. `outside`: came from a stranger, so it is cleaned. `adds`: summed when many are gathered |
| `places.json` | `box` `[left, top, wide, tall]` as shares, or `at`: `pointer`, `icon`, `it`; `ground`: `edge`, `windows`, `none` |
| `motions.json` | `ms`, `pivot`, `steps` `[{ms, ease, x, y, turn, wide, tall, see, blur, light}]` (x and y as shares of the thing's own size, what is left out is at rest), `calm`: `fade`, `colour`, `at-once`, and `for`: `come`, `go`, `do` |
| `materials.json` | numbers one shader reads for all of them, `weight`, `bounce`, `leave`, `sounds` `{come, hit, go}` |
| `styles.json` | the numbers of the pose clock, shake, smear, blur, line and grain |
| `forces.json` | gravity, drag, wind, spring, bounce, friction, and the like |
| `effects.json` | `file`, `ms`, its own settings with their start, least and most, `wipes` |
| `looks.json` | `kind`: `words`, `pick`, `card`; `ms` for a pick; `file` |
| `settings.json` | what `set` may change: `kind`, `start`, least and most or choices |
| `actions.json` | what one yes covers: `moving`, `size`, `ms`, `sound_ms`, `tap_first`, `lasts_for` |
| `limits.json` | every limit, with who set it and why |
| `together.json` | times, sizes and words of a moment on several computers: `value`, or `text` with `look`, `size`, `place` |
| `pieces/pictures.json`, `sounds.json`, `songs.json` | `files`, `shape`, `wide_by_tall`, for sounds `takes` `[{file, starts_ms, ms}]`, and always `licence`, `made_by`, `from`, `may_ship`, `may_pass_on` |
| `pieces/lives.json` | what only the app has, in `pieces` of `play`: `wide_by_tall` (`screen`: the shape of the screen it is on), `without`: the picture when nobody gives it, null for none. `waits`: this app doesn't give it, so it is not offered |

## A moment as a film

**The player has no clock of its own, so a moment is filmed off the screen:** a second page that nobody sees, its time set by hand, one picture for each frame, and the sounds laid under them afterwards. Nothing is heard meanwhile, and what plays on the stage goes on untouched. `show/film.mjs` is the page's side, `MomentFilm.swift` the Mac's, `test/film.mjs --video` the browser's and a server's.

| `window.moments.film(row, given)` | Gives |
|---|---|
| `given`: as for `play` (`blanks`, `people`, `pieces`, `calm`, `seed`, `scale`), and `ground`: `colour` (the moment's own, as on its tile) or `clear` | `ms`: how long the film is. A moment that ends: until nothing is left to see or hear, at most 30 s. One that stays: 10 s |
| `at(ms)` | draws that time. `done: true` when nothing comes after |
| `end(ms)` | `sounds` of a film that long, and `said`: words the moment would speak |

It is filled in with the usual facts (`test: true`), and the same seed gives the same film.

**A film tells the whole story:** what waits for a tap, a flick or a long press is looked at for a while, then a finger does it, one thing after the other, as a person would. What only ends the moment is left alone, and a mode is filmed as it comes. With a `clear` ground nobody sees the finger.

**One list says what is heard**, so no filmer has rules of its own: `[{name, kind, file, from, at, until, loud, speed, loop, round, fade}]`, times in ms. Start `file` at `from` and play it from `at` to `until` of the film, `speed` times as fast (higher too, like a tape) and at `loud`. `loop`: the first `round` ms again and again (0: the whole file). The last `fade` ms go quiet. Hushes, a piece's next sound taking the place of its last and six at once are already in it.

```swift
let film = MomentFilm(files: player, own: mine)     // learn(rows) as on the stage
try await film.save(row, as: .video(width: 1920, height: 1080, fps: 30), ground: .colour, to: url) { share in }
try await film.save(row, as: .gif(width: 480, fps: 15), to: gif)
```

A video is H.264 (`.mp4`); with a `clear` ground it is HEVC with alpha and a `.mov`. The file must not be there yet. Cancel the task and no file is left. The numbers are in `read-data/film.json`.
