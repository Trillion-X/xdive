# MomentMaker

The place where a person plays, makes, changes and sends moments, and the wheel round the pointer. Native SwiftUI, made
of the shared Mac parts. It knows no app, no service and no player: everything goes through `MomentMakerHost`.

## Files
- `MomentMakerHost.swift`: the closures an app fills in, and the plain things that go through them.
- `MomentKeeper.swift`: that host, ready-made, for an app whose moments live in the keeper of `play-moments`.
- `MomentValue.swift`: a row as plain data.
- `MomentMakerModel.swift`: the panel: finding, making, running, keys. Also the wheel's model.
- `MomentCardModel.swift`: one moment being changed: the sentence, trying on, taking, undo, sending, its videos.
- `MomentEmoji.swift`: every emoji of the system, as pictures to pick.
- `MomentWalk.swift`: where a key goes, how a slider counts, what the wheel points at. Pure.
- `MomentHead.swift`: how a moment looks in a list: `MomentIcon`, its icon on its colour, for every button and row of an app too, and the line on the card where icon, name, group and colour are changed and the moment is switched on or off.
- `MomentMakerPanel.swift`, `ChangeCard.swift`, `SentenceView.swift`, `WordPicker.swift`, `MomentWheel.swift`: what is drawn.
- `SnugScroll.swift`: as tall as its content, up to a limit. `LittleDesktop.swift`: the small desktop, and `MomentStill`, a still drawn from a row until there is a picture file.
- Numbers, words and pickers are rows: `tools/screen-look/read-data/mac-look/moment-maker.json`. A new kind of word gets
  its picker there (`picker.kinds`), with no code. One without a row opens `other`, or a slider when it has a least and a most.

## What an app does
```swift
// Its moments live in the keeper of play-moments: this is all of it. `tables` and `stage` are of MomentStage.
let keeper = MomentKeeper(ask: { try await service.ask($0, $1) }, note: show, still: { tables.still($0, $1).map(Image.init(nsImage:)) },
                          alive: { row, lives in AnyView(MomentPictureView(stage: stage, row: row, lives: lives)) }, softly: playAtAThird)
let model = MomentMakerModel(host: keeper.host)          // friends, send, invite, listen and film are set in the host, where there are any
model.change(try await keeper.moment("chime"))           // opens one to change it, from anywhere in the app

// Or everything by hand
let model = MomentMakerModel(host: MomentMakerHost(find: …, read: …, put: …, make: …, play: …, stop: …, keep: …,
                                                   send: …, friends: …, invite: …, view: …, listen: …, head: …, stands: …, forget: …, film: …, note: …))
MomentMakerPanel(model: model)           // 548 by 700, or size: what there is room for. Nothing is drawn behind it
model.press(.escape)                     // false: nothing was left to close, so the app closes the panel
model.running = [...]                    // whenever something starts or ends
model.send(item)                         // opens the card of one with the faces out, from a wheel for example
model.card?.lookForFriends()             // whenever somebody comes or goes
model.card?.heard(friendID, MomentAnswer("Playing for Juno", plays: true))   // what became of it, nil takes the line away

let middle = MomentWheel.middle(for: pointer, on: screen.visibleFrame)   // on the pointer, further in near an edge
let wheel = MomentWheelModel(items: eightFavourites, host: host, start: pointerFromMiddle)   // while the shortcut is held
MomentWheel(model: wheel, host: host)    // in a clear panel of MomentWheel.size() round that middle
wheel.move(to: offset)                   // from the wheel's middle, down is more
wheel.letGo(at: pointer)                 // when the shortcut is let go
wheel.number(3, at: pointer)             // the numbers 1 to 8
```

## Rules it keeps
1. There is one living picture at a time: the tile under the pointer, or the big one on the card. Choices are stills. The big
   picture shows the person's own moment with the choice under the pointer in it, and goes back when the pointer leaves. Until
   it can be seen (`lives(true)`) the still stands there, and then only its ground: nothing is drawn twice.
2. Changes wait for each other, so none is lost, and each one can be undone.
3. Escape stops what runs before it closes anything. The app closes the panel when `press` did not use the key.
4. The clipboard is only read on a click. Before that only its kinds are looked at.
5. No number is shown until Tab is pressed on a slider.
6. The wheel and a small button show one clear thing (`MomentPicture.Size.small`): the icon, else the still, else the biggest
   picture of the row. With words typed, the panel is only as tall as what was found.
7. In a menu lower than `panel.tight`, "And then…" and the field for words step aside while a word is being changed, and come
   back when its picker closes. The choices need that room.

8. Behind Send are the faces and, under them, the videos a moment can become: rows of `videos.kinds`, so another size or a GIF
   is a row, no code. One is made at a time, a click on it stops it, and it goes on when the maker is closed. Whoever waits gets the
   Mac's share list where it stands. Anybody else gets one quiet line. A changed moment has no video yet. While
   `ShareList.isOpen`, an app must not close the maker because of a click somewhere else.
9. One that waits for something ("When somebody buys something") has a switch: in the corner of its tile, always while it is on
   and else with the pointer, and at the end of the line on its card. Words that say when ("when I make a sale, …") are the
   order itself, so what they make is kept and on at once. The ready-made ones that are on stand together at the top the next
   time the panel opens. One that has to know something first asks it, and the answer switches it on.
10. Keep is only there when there is something to keep. What is theirs can be thrown away on the card, and one line brings it back.

## Keys
Arrows and Return walk and take, on the tiles, in the sentence, in a picker, among the faces and the videos. On a tile Command D, S and
Return are heart, send and change, and Command O switches one on or off; a right click lists the same. On the card Command Z, Shift Command Z and Command S are undo, redo and keep.

## Looking at it
`MOMENT_PICTURES=<folder> swift test --filter MomentMakerPictures` draws every state, light and dark, in windows that are never
shown, with the made-up host in `Tests/MomentMakerTests/MadeUpHost.swift`.
