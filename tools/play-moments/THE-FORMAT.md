# A moment, written down

A moment is anything fun that happens on a screen. It is one row of plain data. What we ship, what a person makes and what an AI makes are the same kind of row, so all of it can be opened, changed, saved and shared.

Read a row as one sentence: **when** this happens, **do** these steps, for **who**, **where**. **While** it runs, listen for these. It **ends** like this.

```json
{"id":"cha-ching","name":"Cha-ching","words":"{name} bought something. {shown}.",
 "when":[{"on":"sale"}],
 "do":[{"play":"sound:cash-register"},
       {"play":"{coin}","for":4000,"with":{"many":"{amount}","force":"fall","size":0.03,"material":"metal"}},
       {"text":"+{shown}","at":300,"for":3000,"move":"rise","with":{"look":"banner"}}],
 "blanks":{"coin":{"label":"What falls?","kind":"picture","start":"picture:gold-coin"}}}
```

## The fields

| Field | What it is | Left out | Limits |
|---|---|---|---|
| `id` | its own word | made from the name | 1 to 64 of a to z, 0 to 9 and hyphen |
| `name` | what people call it | the first words of `words` | 1 to 40 characters |
| `words` | one sentence that says what happens | **not saved without it** | 1 to 140. Shown when things must hold still, read aloud by VoiceOver, kept in the notice list |
| `icon` | a picture, or `symbol:` and a name | the first picture in `do` | one |
| `colour` | #RRGGBB | the list's own | one |
| `group` | the group it is put in | the one it came in, or “Yours” | 1 to 40 characters. The keeper takes it out of the row and keeps it beside it, on each computer |
| `when` | what sets it off, a list of triggers | nothing. It can always be tapped | 0 to 8 |
| `who` | who it is for | `me` | `me`, `picked` (chosen when sent), `room`, `stream`, `together` (everyone who joined), or a group |
| `people` | fewest and most who join | `[1,1]` | 1 to 32. Only for `together` |
| `where` | where it happens | `screen` | a row of `places.json` |
| `do` | the steps | **not saved without it** | 1 to 24 |
| `while` | what it listens for while it runs: `{when, do}` | nothing | 0 to 12 |
| `count` | named boxes for numbers | none | 0 to 6 |
| `ends` | what ends it, a list of triggers | after its last step | 0 to 8 |
| `goodbye` | the steps it does when it ends by itself or somebody switches it off. A stop skips them | nothing | 0 to 12 |
| `blanks` | what the person fills in | none | 0 to 8 |
| `how` | seven settings, below | each one's own | |
| `still` | the picture for people who want no motion | the first picture | one |
| `from` | who made it: `by`, `licence`, `based_on` | you | 0 to 20 names in `based_on` |

A row never says what permission it needs, how safe it is, or whether it is switched on. Those are worked out and kept beside it, on each computer. The order of its fields says nothing.

### A trigger: `{on, if, nth}`

- `on`: a word. `events.json` lists the words and the facts each one brings. A new event is a new word.
- `if`: facts that must all be true.
  - One value means exactly that. Words match whatever their capitals.
  - Two numbers mean from here to here, both included. `null` leaves that side open: `[100,null]`.
  - A list of words means any of them.
  - A time is `17:30`, a date `04-17`, a day `Friday`. `5:30 pm`, `April 17` and `weekdays` are understood and kept that way.
  - Everything that happens also has the `hour` (0 to 23), the `day` (`Friday`) and the `date` (`12-24`) it happens at. `{"on":"work.done","if":{"hour":[22,6]}}` is at night. Only `hour` goes over midnight.
  - In a row with `gather`, `many` is how many came together: `{"on":"joined","if":{"many":[3,null]}}` needs three at once.
  - In the row's own `when` nothing plays yet, so its boxes and what the app counts (`{streak}`, `{working}`) mean nothing there. They are for `while`, `ends` and `pick`.
- `nth`: every so many times, counted for you: `{"on":"joined","if":{"kind":"ai"},"nth":3}` is every third AI, with no box. Left out: every time. If the event brings a running `total`, every multiple of it, and `{total}` is then that multiple: “200 likes”, also when it went from 180 to 230.

### A step does exactly one thing

| Field | What it does |
|---|---|
| `play` | Plays `kind:name`. Kinds: `picture`, `sound`, `song`, `effect`, `model`, `face`, `video`, `live`, `tap`, `moment`. A picture may be any emoji: `picture:🌮`. Moments may nest 3 deep |
| `text` | Shows words, 280 characters at most. With a `voice`, says them too, 160 at most |
| `change` | Changes something that is already there. `into` turns it into another picture: `{"change":"clay","into":"picture:snail"}` |
| `stop` | Makes something leave |
| `count` | Changes boxes: `{"coins":"+5"}` adds, `"-1"` takes away, `0` sets. Never below 0 |
| `set` | Changes a setting until the moment ends: a row of `settings.json`. **A mode is a row that sets things and stays** |
| `pick` | Plays one of 1 to 24 options: `{do, if, chance, name}`. Options whose `if` fails drop out. Those with the most facts win. Then `chance` (1 to 1,000, left out: 1) decides |
| `tell` | Says that something happened. It does nothing by itself. Other rows may listen for that word |

### And how it does it

| Field | What it is | Left out | Limits |
|---|---|---|---|
| `at` | milliseconds from the start of the list it is in | 0, so steps start together | 0 to 86,400,000 |
| `for` | how long, in milliseconds, or `stay` (until the moment ends). On `change`: how long it takes to get there. On a thing that crosses the screen: how long the crossing takes | a sound's or video's own length, `stay` for `set`, a motion's own time for `change`, 4,000 for the rest | 50 to 2,592,000,000 (30 days) |
| `every` | do it again after so many milliseconds. `for` then says how long to go on (left out: until the moment ends), and each one has its own length | once | 250 to 86,400,000 |
| `as` | a name for the thing | none | 1 to 40 characters |
| `seat` | on a step that is made for each person: only for the one at this place. 1 started it | everybody | 1 or more |
| `where` | a place, as above | the row's | |
| `move` | how it comes. On `change`: what it does now | `appear` | a row of `motions.json` |
| `leave` | how it goes | its material's own ending | a row of `motions.json` |
| `with` | the settings below | each one's own | |

### The settings in `with`

Every player reads the same ones, so any look fits any thing.

| Setting | Left out | Limits |
|---|---|---|
| `many` | 1 | 1 to 400 |
| `size`, a share of the screen's width. On a tall screen, of nine tenths of its height, and never wider than the screen | 0.1 | 0.01 to 1 |
| `place` | `middle` | `middle`, `top`, `bottom`, `left`, `right`, `top-left`, `top-right`, `bottom-left`, `bottom-right`, `my-edge`, `pointer`, `anywhere`, a thing's name, or `[across, down]` from 0 to 1 |
| `beside`: `[right, down]`, shares of the screen's width | on the place itself | -1 to 1. Next to a thing or a cursor, and it goes along when that moves |
| `depth` | 0 | -1 far to 1 near. Below 0 it is scenery: nothing bounces off it or touches it. Near things have wider shadows, drift more with the pointer and cover far ones |
| `force` | `still` | a row of `forces.json` |
| `speed` | 1 | 0 to 4 |
| `cut`, for a `video`, a `sound` or a `song`: `[from, to]` in milliseconds, `to` null for its end. The step is then as long as that part. With a longer `for` it goes round inside the part | all of it | from 0, `to` after `from` |
| `material` | the picture as it is | a row of `materials.json` |
| `style` | `smooth` | a row of `styles.json` |
| `colour` | the look's ink | #RRGGBB |
| `level`: how far an effect goes, such as the height of the water | the effect's own | 0 to 1 |
| `loud`, a part of the row's | 1 | 0 to 1 |
| `voice` | silent | a voice from the voice list |
| `look`, for words and picks | `plain` | a row of `looks.json` |

On `change`, a number written as words adds or takes away: `"speed":"+0.05"`, `"many":"+1"`.

A setting that is about somebody (`cursor.size`) may be one value, or one for each name or group: `{"set":{"cursor.size":{"Juno":3,"group:night":0.5}}}`. `cursor.parts` is one word or a list of them, `cursor.place` a place, `[across, down]` from 0 to 1 or null, and `cursor.moves` says how it moves when something happens: `{"finished":"jump"}`, or for each person `{"Juno":{"finished":"jump"}}`.

### The settings in `how`

| Setting | Left out | Limits |
|---|---|---|
| `loud` | 0.6 | 0 to 1 |
| `quiet`: on a call, in a show, in a recording | `later` | `later`, `skip`, `words` (only the sentence), `play` |
| `again`: it fires while it runs | `join` | `join` (does `do` again inside the same moment), `again` (another copy), `restart`, `ignore` |
| `gather`: wait this long and make one of many | 0 | 0 to 60,000 |
| `rest`: the shortest time between two | 4,000 | 0 to 86,400,000 |
| `most`: `{times, per}` | 60 per hour | 1 to 1,000 per `hour`, `day` or `ever` |
| `keep`: it is there again after a restart, where it was | gone | `true` |
| `line`: waits its turn. A bigger number goes first | does not wait | 1 to 9. All rows with a `line` share one line, one plays at a time, 12 wait at most |

A person's own tap on their own screen skips `rest` and `most`.

### Boxes and blanks

A box in `count` belongs to its row, and no other row can read it: `start` (0, a number or a blank), `most` (1,000,000,000), `each` (left out: one number for all. `true`: one for each person), `keep` (left out: gone at the end. `true`: still there tomorrow).

A blank: `label`, `kind` and `start`. Kinds: `words`, `number`, `picture`, `sound`, `song`, `effect`, `video`, `face`, `person`, `colour`, `moment`, `time`, `date`, `choice` (with `choices`, a list of words). A blank may be filled in again while its moment runs, and everything that uses it changes.

## The rules

1. **Names in curly brackets are filled in.** `{name}` comes from the event, a blank, a box, or a fact the app keeps, in that order. `{names}` turns twenty people into "Juno, Pax and 18 more". A field that is only `{amount}` becomes a number. `{from}` is who started or sent the moment, everywhere in it. The person at this computer reads their own name there, and where nobody knows who it was, it says "somebody". Any other name nobody knows becomes nothing. A blank's `start` and the numbers in an `if` may be names too: `{"on":"sale","if":{"amount":["{limit}",null]}}`. There is no arithmetic: different sizes use `pick`.
2. **`it` is the one thing the event is about**, and `other` is what it touched. `{"stop":"other"}` removes the one brick the ball hit. `{"stop":"brick"}` removes them all. `it` is also a place. `cursor`, `view`, `icon` and `stickers` always exist and belong to the app. `cursor:{name}` is the cursor of that person or AI.
3. **In a `together` moment** a step with `{name}` in its `as` is made once for each person. The computer that started it keeps the numbers.
4. **While a `beat` is set**, taps, repeats and sounds wait for the next sixteenth. Nobody can be off.
5. **It ends** when something in `ends` happens, or when nothing is left: no thing on the screen, no sound, no setting, no step still waiting. A row with a `while` may show nothing for 30 seconds first, unless it only listens to its own things and they are all gone, or it stands in the line. At the end, what has a length finishes, what stays leaves, and every setting goes back. **A stop skips all of that and clears the screen at once.**
6. **Two lists never fight.** `do` starts at the beginning. A list inside `while` or `pick` starts when it is set off, and its `at` counts from there.
7. **A word nobody knows is carried and shown, never guessed.** That step does not play, and the check says which word. A number past its limit is brought back to the limit.
8. **Words from outside are cleaned before they are shown or spoken:** no links, emails or phone numbers, none of the blocked words, never longer than the limit. The core does it. A row can't forget it.
9. **The same event counts once.** An event with an `id` that was heard before does nothing.
10. **A test is a test all the way.** Its numbers never reach a kept box, a goal or a reply.
11. **Money:** `amount` is in US dollars, to compare. `shown` is what the person paid, in their own currency, to show.
12. **In a row that isn't only for `me`**, `{name}` is the name for friends, and nothing may carry a file name, a command, a message or an AI's reason.

## The odd cases

- **Names.** A thing nobody named is called what it plays: `picture:🌮`. Words are called `words`. `{from}` is whoever started the moment, also when `{name}` is somebody else by now.
- **`it` as a place is where it happened.** The name of a thing as a place means on that thing, and what is put there goes along with it, unless a force of its own moves it. The same for `where: cursor`.
- **Edges.** For two people `my-edge` is left and right, then come the bottom and the top. In a moment for one it is the bottom.
- **A new `place` for a thing that follows** means go there. For any other it means be there.
- **What stands still is never cut off** by the edge of the screen. With `depth` below 0 it is scenery: nothing bounces off it.
- **A `count` trigger with a box in its `if`** is about that box. One number for all still brings the `name` of who changed it.
- **A box with `each`** is one person's number where the step is about one person. Everywhere else it reads “Juno 5, Pax 4”, and on a board (a look with `lines`) every one has their own line.
- **A box may hold words:** `{"count":{"holder":"={name}"}}`. `{holder}` is then that name, and an `if` can ask for it. Adding a number to words starts at 0.
- **`{others}`** is everybody in this moment except `{name}`. With two people it is the other one.
- **Words without a `size`** are as big as their look.
- **An `if` in `while`, `ends` or `pick` may use names:** `{"amount":["{goal}",null]}`.
- **`many` that becomes 0** shows nothing.
- **`finished` means the thing is over:** its video or sound ended, its `for` is up, or its path is walked to the end. A `change`, a motion on it, or catching up with what it follows is not the end.
- **`stop` with a name** also ends what comes again and again under that name.
- **`change` with `every`:** `for` says how long to go on changing. Without `every` it gives the thing a new end, from now.
- **Again with other blanks:** they are for the new things. What is there keeps what it came with.
- **Somebody joins later:** they get their own things, and nobody else's change.
- **At the end** steps that still wait are dropped, except those the last event set off. The event that starts a moment can't end it.
- **After a pause** (a page that slept) a repeat plays once, not all it missed, and what is over by then never shows.
- **No motion wanted:** many moving things become one that stands still. What somebody plays may move: a game they joined, or a moment they set off themselves that listens for their taps, keys or pointer.
- **Most at once:** 400 things on a screen, 64 moments, 6 sounds. The oldest sound makes room, never the music. The same sound twice in one instant is one sound.

## Events while it runs

| Word | When | What it brings |
|---|---|---|
| `tap`, `hold`, `flick` | someone presses a thing. One that has weight flies the way it was flicked, by itself | `thing`, `name` (who) |
| `let-go` | someone stops holding a thing | `thing`, `name`, `held` in milliseconds |
| `touch` | two things meet | `thing`, `with`. Each pair counts both ways |
| `lands` | a falling thing comes to rest | `thing` |
| `leaves` | a thing goes past an edge | `thing`, `past`: `left`, `right`, `top`, `bottom`, `my-edge` (`name` is whose) |
| `finished` | a video, sound or path comes to its own end, or a thing's `for` is up | `thing` |
| `count` | a box changed | every box, and `name`: whoever changed it, or nobody |
| `wipe` | someone wipes an effect away | `thing`, `wiped` from 0 to 1 |
| `shake`, `close`, `key` | the pointer is shaken, a card is closed, a key is pressed in a game | `key` |
| `unused` | nobody plays with this moment: no tap, throw, key or word it waits for. A game that goes away by itself has it in `ends` | `minutes`, once for each time |
| `idle` | nobody touches the computer at all | `minutes`, once for each time they are away |

An event that was gathered brings `many`, how many it was made of. When a row is joined while it runs (`again: join`), the new event's facts and blanks count for the steps it sets off. What is there already keeps its own.

In a friend's row, `set` and `tell` do nothing: they would turn your switches and set off your own moments.

Everything from outside (`work.done`, `sale`, `joined`, a word another row told) can be listened for in the same way.

## Times and birthdays

`{"on":"time","if":{"at":"17:00","day":"Friday"}}` comes by itself, where the person is. With only a `day` or a `date` it comes at 9 in the morning. `{"on":"birthday","if":{"name":"Juno","date":"04-17"}}` comes every year on that day at 9, or at its own `at`, and `{name}` is Juno. A computer that slept through it catches up on the same day. Without its `date` it never comes, so ask for the day.

## What nobody here can see

A sale, a new follower or a goal happens somewhere else, so somebody has to say so: an AI, or one line in the program that knows. `moments_tell` with `{"on":"sale","name":"Juno","amount":25,"id":"order-17"}` sets off every row that is on and waits for a sale. The same `id` counts once. A word nobody has yet (`the oven is hot`) can be told the same way. What this computer sees by itself, such as finished work or somebody who joins, can't be told, so nobody can make it up.
