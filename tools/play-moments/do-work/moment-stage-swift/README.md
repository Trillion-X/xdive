# MomentStage: the Mac stage of play-moments

It shows the web player (`show/moments.html`) over the person's desktop and answers for the Mac: sound, clicks,
pointer, windows and keys. It knows nothing about any app, any row or any piece. The messages between it and the
page are in `../../HOW-THE-PARTS-TALK.md`.

## What it does

| | |
|---|---|
| Window | One see-through, non-activating panel per display that shows something, level 25 (above the menu bar, below every menu) |
| Clicks | Pass through everywhere except inside the boxes the player names. A press stays where it started until it is let go |
| Stop | `stop()` hushes and takes the panel away before it asks the page. A page silent for 1 s is thrown away |
| Warm | The web view is kept for a minute after the last moment, in no window |
| Loads | Only `moments://player/…`: the player's folder, the person's own files (`own/…`) and handed pieces. A content rule blocks every other address |
| Knows | `learn(tables)`: rows the player doesn't have, such as an app's own events and a person's own pictures. Every page gets them before it plays |
| Ground | Boxes of the visible parts of window tops, at most 10 a second. Bounds only, never names, no permission |
| Keys | Only while the player wants them and the person clicked in. Escape or a ⌘/⌃ shortcut gives them back |
| Nothing left | No panel, monitor, observer or repeating timer. One one-shot timer until the warm page is freed |
| Safety | A moment still there 30 s after its own end is stopped. A page that hangs is found within about 5 s |

## Pictures of moments

`MomentPictureBox(stage:)` (AppKit) and `MomentPictureView(stage:row:)` (SwiftUI) play a row inside their own box, with
the same page and code. `play(row, with:, sound:)` starts it, asked again with a changed row it swaps at once, `stop()`
ends it. All of them share **one** warm web view: the one asked last has it, the others show their `still` (or, without
one, their last frame). No clicks, keys or pointer, no sound unless `sound: true`, and nothing a picture does reaches
the app: every play is a test. The page gets the box as its screen and `scale`, the box's share of the person's screen.
Hidden, covered or taken out of its window, it runs nothing, and plays again from the start when it is seen. A moment
that ends stays ended. Played with no `event`, one that waits for a sale shows a made-up sale.

```swift
let picture = MomentPictureBox(stage: moments, still: thumbnail)
picture.play(row, with: ["event": tryEvent])   // on hover
picture.stop()                                 // the pointer left
```

`MomentTables(files:, own:, stills:)` is for what needs no page: the stills that were drawn when the tool was built
(`still`), and the first take of a sound (`sound`). It learns the same rows as the stage. An app draws the stills of the
moments only it has into a folder of its own, `node test/stills.mjs --app rows.json --out FOLDER`, and names it in `stills`.

## Keys, keeping, and the rest

`play(row, with: ["key": …, "by": …, "again": …, "kept": …])` passes them to the page as they are. A key that is on a
page already goes to that page, also when the pointer is on another display by now. `fill(key:)`, `end(key:)` (what
stays leaves and `goodbye` plays) and `stop(key:)` find it by the key; `stop()` stops everything and is the fastest.
Everything `told` and `app` give carries the key; `ended` says `left`, how many runs of that key go on.
`await keep()` gives `[{key, kept}]` of every page that answers within 300 ms.

While the player asks for the front window it gets that window's box (at most 10 a second, never a name). Other
people's and AIs' pointers are the app's to give: `onPointers` says whose are wanted, `pointer(who:at:)` passes one on,
in global points from the top left of the main display.

`run` and `piece` numbers given to the app are the stage's own (page number x 1,000,000 + the core's number), since
each display has its own core. `stop(run:)` and `fill` take these; the app learns a run from `told("words", …)`.

The page only speaks to the Mac through this: the core's `tell` comes to `told`, and the app calls `hear` to give it
back to whoever should know.

## Putting it into xDive

xDive keeps its own copy of the tool folders it ships, so `tools/play-moments` goes to `xdive/tools/play-moments`.

`app/Package.swift`, under `dependencies:` of the package:

```swift
        // The Mac stage of play-moments (tools/play-moments/do-work/moment-stage-swift): moments over the desktop.
        .package(name: "MomentStage", path: "../tools/play-moments/do-work/moment-stage-swift"),
```

and under `dependencies:` of the `XdiveClient` target:

```swift
                .product(name: "MomentStage", package: "MomentStage"),
```

`scripts/stage-tool-data.sh`, inside the `for item in \` list:

```sh
  play-moments/show \
  play-moments/do-work/moments.mjs \
  play-moments/built-stored-bytes \
  play-moments/pieces \
```

The app (in `XdiveClient`):

```swift
import MomentStage

let moments = MomentStage(
    files: Bundle.main.resourceURL!.appendingPathComponent("brain/tools/play-moments"),
    own: whereTheServiceKeepsThePersonsFiles,
    host: .init(
        sound: { sound in /* play sound.file from sound.startsMs, at sound.loud, sound.speed, sound.loop; keep by sound.piece; sound.key */ },
        hush: { piece in /* stop that piece, or all of them when nil, within 30 ms */ },
        say: { words, voice, loud in /* speak */ },
        app: { command in /* command["thing"]: cursor, view, icon, stickers; command["back"]: as it was */ },
        told: { word, body in /* tell, count, words, ended, set, unset: give them to the service */ }))

// xDive's own clicking must pass through the stage's windows, except where a thing takes clicks.
moments.onWindows = { through, takingClicks in
    for (number, ignores) in through { OwnWindows.set(number, ignoresMouseEvents: ignores) }
    OwnWindows.setTakingClicks(takingClicks, source: "moments")
}

moments.play(row, with: ["event": event, "facts": facts])          // on the display with the pointer
moments.play(row, with: ["display": NSNumber(value: displayID), "pieces": ["picture:my-dog": "/path/dog.png"]])
moments.hear(event); moments.fill(run, blanks); moments.stop()     // the panic key and "Stop" call stop()

moments.play(row, with: ["key": runKey, "by": who])                // the service's run_key
moments.end(key: runKey)                                           // switched off; stop(key:) without the goodbye
let kept = await moments.keep()                                    // before quitting; give each back as "kept"
moments.onPointers = { names in /* send their pointers while named */ }
moments.pointer(who: "Juno", at: point)
```

`with` carries `event`, `blanks`, `people`, `test` and `facts` to the player as they are, plus `display` and `pieces`
for the stage. All of it must be plain JSON values; otherwise `play` returns false.

## Testing

```sh
swift test --scratch-path /tmp/moments/swift -j 4
```

Its windows are placed far outside every display, sound and keys are only recorded, and the pointer, screens and
window list are made up. Nothing is seen, heard or taken from the person at the Mac. Because of that one thing stays
unproven: that macOS then hands a click to the app underneath. It answers that only for points on a display.
